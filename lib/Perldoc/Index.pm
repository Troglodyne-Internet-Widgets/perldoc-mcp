package Perldoc::Index;

# ABSTRACT: A SQLite FTS5 index of POD, chunked by section

use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aas';

use DBI                    ();
use DBD::SQLite::Constants qw{:dbd_sqlite_string_mode SQLITE_OPEN_READONLY};
use File::Basename         qw{dirname};
use File::Path             qw{make_path};
use File::Spec             ();
use Time::HiRes            ();
use Readonly;

# Bump when the schema changes in a way that an old index cannot be read with.
Readonly our $SCHEMA_VERSION => 1;

# Weights of the columns of chunks_fts for bm25(): module, section, body.
Readonly our @BM25_WEIGHTS => ( 10.0, 4.0, 1.0 );

Readonly my @SCHEMA => (
    q{CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT)},
    q{CREATE TABLE IF NOT EXISTS archives (
        id INTEGER PRIMARY KEY,
        source TEXT NOT NULL,
        path TEXT NOT NULL,
        dist TEXT,
        version TEXT,
        author TEXT,
        status TEXT NOT NULL,
        indexed_at REAL NOT NULL,
        UNIQUE (source, path)
    )},
    q{CREATE TABLE IF NOT EXISTS docs (
        id INTEGER PRIMARY KEY,
        archive_id INTEGER NOT NULL REFERENCES archives(id) ON DELETE CASCADE,
        module TEXT NOT NULL,
        file TEXT NOT NULL,
        abstract TEXT
    )},
    q{CREATE INDEX IF NOT EXISTS docs_module ON docs (module COLLATE NOCASE)},
    q{CREATE INDEX IF NOT EXISTS docs_archive ON docs (archive_id)},
    q{CREATE TABLE IF NOT EXISTS chunks (
        id INTEGER PRIMARY KEY,
        doc_id INTEGER NOT NULL REFERENCES docs(id) ON DELETE CASCADE,
        ord INTEGER NOT NULL,
        level INTEGER NOT NULL,
        heading TEXT NOT NULL,
        section TEXT NOT NULL,
        module TEXT NOT NULL,
        body TEXT NOT NULL
    )},
    q{CREATE INDEX IF NOT EXISTS chunks_doc ON chunks (doc_id, ord)},
    q{CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
        module, section, body, content='chunks', content_rowid='id', tokenize='porter unicode61'
    )},
    q{CREATE TRIGGER IF NOT EXISTS chunks_ai AFTER INSERT ON chunks BEGIN
        INSERT INTO chunks_fts (rowid, module, section, body) VALUES (new.id, new.module, new.section, new.body);
    END},
    q{CREATE TRIGGER IF NOT EXISTS chunks_ad AFTER DELETE ON chunks BEGIN
        INSERT INTO chunks_fts (chunks_fts, rowid, module, section, body)
            VALUES ('delete', old.id, old.module, old.section, old.body);
    END},
    q{CREATE TABLE IF NOT EXISTS packages (
        source TEXT NOT NULL,
        module TEXT NOT NULL,
        version TEXT,
        path TEXT NOT NULL,
        PRIMARY KEY (source, module)
    )},
);

# The path of the index when nothing names one: $PERLDOC_MCP_INDEX, or else
# index.sqlite under the XDG data directory.
# @returns Str  the path
# @example my $path = Perldoc::Index->default_path();
sub default_path {
    return $ENV{PERLDOC_MCP_INDEX} if defined $ENV{PERLDOC_MCP_INDEX} && $ENV{PERLDOC_MCP_INDEX} ne q{};
    my $data = $ENV{XDG_DATA_HOME};
    $data = File::Spec->catdir( $ENV{HOME} // q{.}, qw{.local share} ) if !defined $data || $data eq q{};
    return File::Spec->catfile( $data, 'perldoc-mcp', 'index.sqlite' );
}

# Open an index.  A writable index is created, with its directory, if it does
# not exist.  A read-only index must exist.
# @param   path      Str   the file, by default default_path()
# @param   readonly  Bool  open it read-only, as a server does
# @returns Perldoc::Index  the index
# @throws  when the file cannot be opened, or holds an index of another schema
# @example my $index = Perldoc::Index->new( path => $file, readonly => 1 );
sub new {
    my ( $class, %args ) = @_;
    my $path     = $args{path} // $class->default_path();
    my $readonly = $args{readonly} ? 1 : 0;

    if ($readonly) {
        die "No index at $path\n" if !-e $path;
    }
    else {
        make_path( dirname($path) );
    }

    my $dbh = DBI->connect(
        "dbi:SQLite:dbname=$path",
        q{}, q{},
        {
            RaiseError         => 1,
            PrintError         => 0,
            AutoCommit         => 1,
            sqlite_string_mode => DBD_SQLITE_STRING_MODE_UNICODE_FALLBACK,
            ( $readonly ? ( sqlite_open_flags => SQLITE_OPEN_READONLY ) : () ),
        },
    );
    $dbh->do('PRAGMA foreign_keys = ON');
    $dbh->sqlite_busy_timeout(10_000);

    my $self = bless { dbh => $dbh, path => $path, readonly => $readonly }, $class;
    $readonly ? $self->check_schema() : $self->create_schema();
    return $self;
}

# Create the tables, if they do not exist, and record the schema version.
# @returns Perldoc::Index  the index
# @throws  when the file holds an index of another schema
# @example $index->create_schema();
sub create_schema {
    my ($self) = @_;
    my $dbh = $self->{dbh};

    # WAL lets a server read while an ingest writes.
    $dbh->do('PRAGMA journal_mode = WAL');
    $dbh->begin_work();
    foreach my $sql (@SCHEMA) {
        $dbh->do($sql);
    }
    $dbh->do( 'INSERT OR IGNORE INTO meta (key, value) VALUES (?, ?)', undef, 'schema_version', $SCHEMA_VERSION );
    $dbh->commit();
    return $self->check_schema();
}

# Die unless the index has the schema that this code reads.
# @returns Perldoc::Index  the index
# @throws  when the schema version differs, or the file is not an index
# @example $index->check_schema();
sub check_schema {
    my ($self) = @_;
    my $version = eval { $self->{dbh}->selectrow_array( 'SELECT value FROM meta WHERE key = ?', undef, 'schema_version' ) };
    die "$self->{path} is not a perldoc-mcp index\n" if !defined $version;
    die "$self->{path} has schema $version, and this code reads schema $SCHEMA_VERSION.  Rebuild it.\n"
      if $version != $SCHEMA_VERSION;
    return $self;
}

# The path of the file of this index.
# @returns Str  the path
# @example print $index->path();
sub path {
    my ($self) = @_;
    return $self->{path};
}

# The paths of the archives of one source that the index holds, whatever their
# status.
# @param   source  Str  the name of the source, such as cpan
# @returns HashRef  each path, mapped to its status
# @example my $have = $index->archives('cpan');
sub archives {
    my ( $self, $source ) = @_;
    my $rows = $self->{dbh}->selectall_arrayref( 'SELECT path, status FROM archives WHERE source = ?', undef, $source );
    return { map { $_->[0] => $_->[1] } @{$rows} };
}

# Add one archive and the documentation in it, in one transaction.  An archive
# of the same source and path is replaced.
# @param   source   Str  the name of the source
# @param   path     Str  the path of the archive in the source, such as A/AU/AUTHOR/Foo-1.0.tar.gz
# @param   dist     Str  the distribution
# @param   version  Str  its version
# @param   author   Str  its PAUSE id
# @param   status   Str  ok, or why the archive has no documentation, or not all of it
# @param   docs     ArrayRef[HashRef]  each with module, file, abstract and chunks, as
#   Perldoc::Index::Chunker::chunk_pod returns them
# @returns Int  the number of chunks added
# @throws  when the database refuses the archive, which is then not added
# @example $index->add_archive( source => 'cpan', path => $path, dist => 'Foo', docs => \@docs );
sub add_archive {
    my ( $self, %args ) = @_;
    my $dbh = $self->{dbh};

    $dbh->begin_work();
    my $ok = eval {
        $dbh->do( 'DELETE FROM archives WHERE source = ? AND path = ?', undef, @args{qw{source path}} );
        $dbh->do(
            'INSERT INTO archives (source, path, dist, version, author, status, indexed_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
            undef, @args{qw{source path dist version author}}, $args{status} // 'ok', Time::HiRes::time(),
        );
        my $archive_id = $dbh->last_insert_id();
        my $doc_sth    = $dbh->prepare('INSERT INTO docs (archive_id, module, file, abstract) VALUES (?, ?, ?, ?)');
        my $chunk_sth  = $dbh->prepare('INSERT INTO chunks (doc_id, ord, level, heading, section, module, body) VALUES (?, ?, ?, ?, ?, ?, ?)');

        my $count = 0;
        foreach my $doc ( @{ $args{docs} // [] } ) {
            $doc_sth->execute( $archive_id, @{$doc}{qw{module file abstract}} );
            my $doc_id = $dbh->last_insert_id();
            my $ord    = 0;
            foreach my $chunk ( @{ $doc->{chunks} } ) {
                $chunk_sth->execute( $doc_id, $ord++, @{$chunk}{qw{level heading section}}, $doc->{module}, $chunk->{text} );
                $count++;
            }
        }
        $dbh->commit();
        $count;
    };
    if ( !defined $ok ) {
        my $error = $@;
        $dbh->rollback();
        die $error;
    }
    return $ok;
}

# Remove one archive, with its documentation.
# @param   source  Str  the name of the source
# @param   path    Str  the path of the archive in the source
# @returns Bool  whether the index held it
# @example $index->remove_archive( 'cpan', 'A/AU/AUTHOR/Foo-0.9.tar.gz' );
sub remove_archive {
    my ( $self, $source, $path ) = @_;
    my $removed = $self->{dbh}->do( 'DELETE FROM archives WHERE source = ? AND path = ?', undef, $source, $path );
    return $removed > 0 ? 1 : 0;
}

# Replace the map from module to archive of one source, from its 02packages.
# @param   source    Str  the name of the source
# @param   packages  ArrayRef[ArrayRef]  each module, version and path
# @returns Int  the number of modules
# @example $index->set_packages( 'cpan', [ [ 'Foo', '1.0', 'A/AU/AUTHOR/Foo-1.0.tar.gz' ] ] );
sub set_packages {
    my ( $self, $source, $packages ) = @_;
    my $dbh = $self->{dbh};
    $dbh->begin_work();
    $dbh->do( 'DELETE FROM packages WHERE source = ?', undef, $source );
    my $sth = $dbh->prepare('INSERT OR REPLACE INTO packages (source, module, version, path) VALUES (?, ?, ?, ?)');
    foreach my $row ( @{$packages} ) {
        $sth->execute( $source, @{$row} );
    }
    $dbh->commit();
    return scalar @{$packages};
}

# Turn free text into an FTS5 query: each word is a quoted term, so that no
# character of the text is read as FTS5 syntax.  A module name such as
# Foo::Bar becomes the phrase "foo bar".
# @param   text  Str  what the caller searches for
# @param   op    Str  how to join the terms, AND or OR
# @returns Str|Undef  the query, or undef if the text has no words
# @example my $match = Perldoc::Index::fts_query( 'Foo::Bar new', 'AND' );
sub fts_query {
    my ( $text, $op ) = @_;
    my @terms = grep { $_ ne q{} } map { s/\A:+|:+\z//gxr } $text =~ m/([\w:]+)/gx;
    return if !@terms;
    return join " $op ", map { qq{"$_"} } @terms;
}

# Search the chunks.  All the words must match; if no chunk has all of them,
# any word may.  First come the chunks of a module that the query names, in its
# case, and the chunks of core whose heading starts with a word of the query,
# such as perlfunc's sprintf for "sprintf vectors".  A lowercase name counts
# only in core, so that a page on CPAN named for a common word, such as http,
# does not.  The perldelta pages of core rank last, because they mention every
# function they changed and document none.  Then bm25 decides.
# @param   query  Str  the words to look for
# @param   limit  Int  the most hits to return, by default 10
# @returns ArrayRef[HashRef]  each with module, section, snippet, dist, version,
#   source and score
# @example my $hits = $index->search( 'Moo has', 5 );
sub search {
    my ( $self, $query, $limit ) = @_;
    $limit = 10 if !defined $limit || $limit !~ m/\A\d+\z/x || $limit < 1;

    # The names and words of the query, between spaces, so that instr()
    # matches whole ones only.
    my $names = join q{ }, q{}, ( $query =~ m/([[:alpha:]_][\w]*(?:::\w+)*)/gx ), q{};

    # The first word of a heading ends at a space or a parenthesis, as
    # pick_section of Perldoc::MCP reads it.
    my $sql = sprintf <<'SQL', @BM25_WEIGHTS;
SELECT c.module, c.section, snippet(chunks_fts, 2, '[', ']', '...', 16) AS snippet,
       a.dist, a.version, a.source, bm25(chunks_fts, %f, %f, %f) AS score
  FROM chunks_fts
  JOIN chunks c ON c.id = chunks_fts.rowid
  JOIN docs d ON d.id = c.doc_id
  JOIN archives a ON a.id = d.archive_id
 WHERE chunks_fts MATCH ?1
 ORDER BY ( instr(?2, ' ' || c.module || ' ') > 0 AND ( c.module GLOB '[A-Z]*' OR a.source = 'core' ) )
       OR ( a.source = 'core'
            AND instr(?2, ' ' || substr(replace(c.heading, '(', ' '), 1, instr(replace(c.heading, '(', ' ') || ' ', ' ') - 1) || ' ') > 0 )
          DESC,
          c.module GLOB 'perl*delta' ASC, score
 LIMIT ?3
SQL
    my $sth = $self->{dbh}->prepare($sql);
    foreach my $op (qw{AND OR}) {
        my $match = fts_query( $query, $op ) // return [];
        $sth->execute( $match, $names, $limit );
        my $hits = $sth->fetchall_arrayref( {} );
        return $hits if @{$hits};
    }
    return [];
}

# Find the documentation of one module.  If more than one archive documents
# it, the archive that 02packages maps it to wins, and then the archive indexed
# last.
# @param   module  Str  the module, such as Foo::Bar, or a page, such as perlfunc
# @returns HashRef|Undef  module, abstract, file, dist, version, source, path,
#   and chunks, each with level, heading, section and body; undef if no
#   archive documents it
# @example my $doc = $index->get_doc('Foo::Bar');
sub get_doc {
    my ( $self, $module ) = @_;
    my $dbh = $self->{dbh};
    my $doc = $dbh->selectrow_hashref( <<'SQL', undef, $module, $module );
SELECT d.id, d.module, d.abstract, d.file, a.dist, a.version, a.source, a.path
  FROM docs d
  JOIN archives a ON a.id = d.archive_id
  LEFT JOIN packages p ON p.source = a.source AND p.module = d.module AND p.path = a.path
 WHERE d.module = ? COLLATE NOCASE
 ORDER BY d.module = ? DESC, p.module IS NOT NULL DESC, a.indexed_at DESC, a.id DESC
 LIMIT 1
SQL
    return if !$doc;
    $doc->{chunks} = $dbh->selectall_arrayref(
        'SELECT level, heading, section, body FROM chunks WHERE doc_id = ? ORDER BY ord',
        { Slice => {} }, delete $doc->{id}
    );
    return $doc;
}

# Count what the index holds.
# @returns HashRef  archives, docs and chunks, each a count
# @example my $stats = $index->stats();
sub stats {
    my ($self) = @_;
    my %stats;
    foreach my $table (qw{archives docs chunks}) {
        ( $stats{$table} ) = $self->{dbh}->selectrow_array("SELECT count(*) FROM $table");    ## no critic (ValuesAndExpressions::PreventSQLInjection)
    }
    return \%stats;
}

1;

=head1 SYNOPSIS

    use Perldoc::Index;

    my $index = Perldoc::Index->new( path => '/path/to/index.sqlite', readonly => 1 );
    foreach my $hit ( @{ $index->search( 'Moo has', 5 ) } ) {
        print "$hit->{module} - $hit->{section} - $hit->{snippet}\n";
    }
    my $doc = $index->get_doc('Moo');

=head1 DESCRIPTION

One SQLite file holds the POD of many distributions, from many sources: a
CPAN mirror, a darkpan, the core documentation of a perl.  The field C<source>
of each archive says which.

The POD of each module is stored as chunks, one for each C<=head1> and
C<=head2>, rendered as text.  An FTS5 table over the module name, the path of
headings and the text of each chunk serves the search.  Lookup by module name
does not need it.

This module only stores and reads.  L<Perldoc::Index::Ingest> fills it, and
L<Perldoc::MCP> serves it.

=head1 THE FILE

The file is C<$PERLDOC_MCP_INDEX>, if that is set, and otherwise
F<perldoc-mcp/index.sqlite> under C<$XDG_DATA_HOME>, which defaults to
F<~/.local/share>.  The index uses write-ahead logging, so a server can read it
while an ingest writes to it.

=cut
