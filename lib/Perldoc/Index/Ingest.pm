package Perldoc::Index::Ingest;

# ABSTRACT: Fill a Perldoc::Index from a CPAN mirror, a darkpan or a perl

use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aas';

use Archive::Tar           ();
use CPAN::DistnameInfo     ();
use File::Find             qw{find};
use File::Spec             ();
use File::Temp             ();
use HTTP::Tiny             ();
use IO::Uncompress::Gunzip ();
use List::Util             qw{any};
use Readonly;

use Perldoc::Index::Chunker qw{extract_pod chunk_pod module_name};

# The first directory of a distribution under which no file is documentation of
# the distribution: tests, bundled copies of other modules, build output.
Readonly my %SKIP_TOP => map { $_ => 1 } qw{
  t xt inc local blib fatlib extlib bundled _build author maint
  examples example eg share corpus benchmark bench
};

# The largest file of an archive that is read, by default.  perlfunc.pod, the
# largest POD of core, is under half of it.
Readonly my $MAX_FILE_SIZE => 4_194_304;

# Archives that Archive::Tar reads.  A zip goes into the index with status
# unsupported, so that each run does not try it again.
Readonly my $TAR_ARCHIVE => qr/\.(?:tar\.gz|tgz|tar\.bz2|tbz|tar) \z/x;

# Make an ingest into an index.
# @param   index          Perldoc::Index  where the documentation goes
# @param   log            CodeRef  called with each line of progress, by default nothing
# @param   http           HTTP::Tiny  the client for a source at a URL
# @param   max_file_size  Int  the largest file of an archive that is read, in bytes
# @returns Perldoc::Index::Ingest  the ingest
# @throws  when no index is given
# @example my $ingest = Perldoc::Index::Ingest->new( index => $index, log => sub { print "$_[0]\n" } );
sub new {
    my ( $class, %args ) = @_;
    die "An ingest needs an index\n" if !$args{index};
    return bless {
        index         => $args{index},
        log           => $args{log}           // sub { },
        http          => $args{http}          // HTTP::Tiny->new( timeout => 60, agent => 'perldoc-mcp ' ),
        max_file_size => $args{max_file_size} // $MAX_FILE_SIZE,
        tmp           => File::Temp->newdir(),
    }, $class;
}

# Whether a path from 02packages names an archive under authors/id that is
# safe to join to the root of the source: AUTHOR/Dist-1.0.tar.gz under the two
# directories of the hash of the author, with no part that is . or ..
# @param   path  Str  the path
# @returns Bool  whether it is safe
# @example valid_archive_path('A/AU/AUTHOR/Foo-1.0.tar.gz')
sub valid_archive_path {
    my ($path) = @_;
    return 0 if !defined $path || $path !~ m{\A [[:upper:]] / [[:upper:]]{2} / [[:upper:]\d-]+ / [^\0]+ \z}x;
    foreach my $part ( split m{/}x, $path ) {
        return 0 if $part eq q{} || $part eq q{.} || $part eq q{..};
    }
    return 1;
}

# Read a 02packages.details.txt.gz.
# @param   file  Str  the path of the file
# @returns ArrayRef[ArrayRef]  each module, version and path, for each line of it
# @throws  when the file does not decompress
# @example my $rows = Perldoc::Index::Ingest::read_packages($file);
sub read_packages {
    my ($file) = @_;
    my $gz = IO::Uncompress::Gunzip->new($file) or die "Cannot read $file: $IO::Uncompress::Gunzip::GunzipError\n";
    my @rows;
    my $in_header = 1;
    while ( my $line = $gz->getline() ) {
        if ($in_header) {
            $in_header = 0 if $line !~ m/\S/x;
            next;
        }
        my ( $module, $version, $path ) = split q{ }, $line;
        next if !defined $path;
        push @rows, [ $module, $version eq 'undef' ? undef : $version, $path ];
    }
    $gz->close();
    return \@rows;
}

# Decide whether a file of an archive can be documentation, and where it is
# inside its distribution.  The first directory of the archive, which
# holds the distribution, is taken off.
# @param   name  Str  the path of the file in the archive
# @returns Str|Undef  the path inside the distribution, or undef to skip it
# @example wanted_file('Foo-1.0/lib/Foo.pm') eq 'lib/Foo.pm'
sub wanted_file {
    my ($name) = @_;
    $name =~ s{\A (?:\./)+}{}x;
    my @parts = split m{/}x, $name;
    return       if any { $_ eq q{..} } @parts;
    shift @parts if @parts > 1;
    return       if !@parts || any { $_ eq q{} || m/\A\./x } @parts;
    return       if @parts > 1 && $SKIP_TOP{ $parts[0] };

    my $rel = join q{/}, @parts;
    return      if $rel =~ m{\A README}x;
    return $rel if $rel =~ m/\.(?:pm|pod) \z/x;
    return $rel if $rel =~ m{\A (?:bin|scripts?) / [^/]+ \z}x && $rel !~ m/\.(?:t|PL|bat|cmd|sh) \z/x;
    return;
}

# The documentation of one file, if it has any.
# @param   rel     Str  the path of the file inside its distribution
# @param   source  Str  the text of the file
# @param   module  Str  the module it documents, to override the guess
# @returns HashRef|Undef  module, file, abstract and chunks; undef if it has no POD
# @example my $doc = Perldoc::Index::Ingest::doc_from_source( 'lib/Foo.pm', $text );
sub doc_from_source {
    my ( $rel, $source, $module ) = @_;
    my $pod = extract_pod($source);
    return if $pod !~ m/\S/x;
    my $chunks = chunk_pod($pod);
    return if !@{$chunks};
    my ( $guess, $abstract ) = module_name( $rel, $source, $pod );
    return { module => $module // $guess, file => $rel, abstract => $abstract, chunks => $chunks };
}

# Add a doc to a set keyed by module.  When two files document one module, as
# Foo.pm and Foo.pod do, the .pod wins, and otherwise the first.
# @param   docs  HashRef  the set
# @param   doc   HashRef|Undef  the doc, as doc_from_source returns it
# @returns Bool  whether the doc went into the set
# @example add_doc( \%docs, $doc );
sub add_doc {
    my ( $docs, $doc ) = @_;
    return 0 if !$doc;
    my $have = $docs->{ $doc->{module} };
    return 0 if $have && ( $have->{file} =~ m/\.pod \z/x || $doc->{file} !~ m/\.pod \z/x );
    $docs->{ $doc->{module} } = $doc;
    return 1;
}

# Read the documentation of a tarball.  Nothing is written to disk: each file
# is read from the archive into memory, and only regular files are read, so a
# link or a path with .. in it cannot reach outside.  No code of the archive
# runs.  A read that fails after some members keeps the docs of those members,
# because each member that Archive::Tar returns is whole.
# @param   file  Str  the path of the tarball
# @returns List  the docs, an ArrayRef of what doc_from_source returns; then
#   the error that ended the read after some members, or undef
# @throws  when no member of the archive can be read
# @example my ( $docs, $partial ) = $ingest->docs_from_tarball($file);
sub docs_from_tarball {
    my ( $self, $file ) = @_;

    # A corrupt archive ends the iteration as the end of the archive does.
    # Only the error of the class tells them apart, and it warns unless told
    # not to.
    local $Archive::Tar::WARN  = 0;
    local $Archive::Tar::error = q{};
    my $next = Archive::Tar->iter( $file, 1 ) or die "Cannot read $file: " . Archive::Tar->error() . "\n";
    my %docs;
    my $members = 0;
    while ( my $entry = $next->() ) {
        $members++;
        next if !$entry->is_file();
        my $rel = wanted_file( $entry->full_path() ) // next;
        next if $entry->size() > $self->{max_file_size};
        add_doc( \%docs, doc_from_source( $rel, $entry->get_content() ) );
    }

    # Archive::Tar reads on past the zero blocks that end an archive, so the
    # junk that some old tars left after them is an error here.
    my $error = Archive::Tar->error();
    return ( [ @docs{ sort keys %docs } ], undef ) if $error eq q{};
    $error = "Cannot read $file: $error";
    die "$error\n" if !$members;
    return ( [ @docs{ sort keys %docs } ], $error );
}

# Get a file of a source onto the local disk.  A source at a path needs no
# copy.  A source at a URL is fetched into the temporary directory of the
# ingest.
# @param   root  Str  the root of the source, a directory or an http(s) URL
# @param   rel   Str  the path of the file under the root
# @returns Str|Undef  the local path, or undef if the source has no such file
# @throws  when the fetch fails for another reason than a 404
# @example my $file = $ingest->fetch( $root, 'modules/02packages.details.txt.gz' );
sub fetch {
    my ( $self, $root, $rel ) = @_;
    if ( $root !~ m{\A https?://}x ) {
        my $file = File::Spec->catfile( $root, split m{/}x, $rel );
        return -e $file ? $file : undef;
    }

    ( my $local = $rel ) =~ s{/}{_}gx;
    $local = File::Spec->catfile( $self->{tmp}->dirname(), $local );
    my $url = $root =~ s{/*\z}{/}xr . $rel;
    my $res = $self->{http}->mirror( $url, $local );
    return $local                                                            if $res->{success};
    return                                                                   if $res->{status} == 404;
    die "Cannot fetch $url: the request did not complete: $res->{content}\n" if $res->{status} == 599;
    die "Cannot fetch $url: the server answered $res->{status} $res->{reason}\n";
}

# Bring the index up to date with one source.  The archives that its
# 02packages names and the index lacks are added, and the archives that the
# index holds and the 02packages no longer names are removed.  An archive
# already in the index is not read again.
# @param   name  Str  the name of the source in the index, such as cpan or darkpan
# @param   root  Str  the directory or URL that holds authors/ and modules/
# @returns HashRef  counts of added, removed, failed and missing archives
# @throws  when the source has no 02packages
# @example my $counts = $ingest->ingest_source( name => 'cpan', root => '/path/to/mirror' );
sub ingest_source {
    my ( $self, %args ) = @_;
    my $name  = $args{name};
    my $root  = $args{root};
    my $index = $self->{index};

    my $packages_file = $self->fetch( $root, 'modules/02packages.details.txt.gz' ) // die "$root has no modules/02packages.details.txt.gz\n";
    my @rows          = grep { valid_archive_path( $_->[2] ) } @{ read_packages($packages_file) };
    $index->set_packages( $name, \@rows );

    my %wanted = map { $_->[2] => 1 } @rows;
    my $have   = $index->archives($name);
    my %counts = map { $_ => 0 } qw{added removed failed missing};
    foreach my $path ( sort keys %{$have} ) {
        next if $wanted{$path};
        $index->remove_archive( $name, $path );
        $counts{removed}++;
        $self->{log}->("removed $name $path");
    }

    foreach my $path ( sort keys %wanted ) {
        next if exists $have->{$path};
        my $status = $self->ingest_archive( $name, $root, $path );
        $counts{ $status eq 'missing' ? 'missing' : $status =~ m/\A error/x ? 'failed' : 'added' }++;
    }
    return \%counts;
}

# Add one archive of a source to the index.  An archive that cannot be read
# goes into the index with its error as its status, so that the next run does
# not try it again.  An archive that the source does not have does not go in,
# so that the next run does.
# @param   name  Str  the name of the source
# @param   root  Str  the root of the source
# @param   path  Str  the path of the archive under authors/id
# @returns Str  the status: ok, empty, unsupported, missing, partial with the
#   error that ended the read, or an error
# @example my $status = $ingest->ingest_archive( 'cpan', $root, 'A/AU/AUTHOR/Foo-1.0.tar.gz' );
sub ingest_archive {
    my ( $self, $name, $root, $path ) = @_;
    my $info = CPAN::DistnameInfo->new($path);

    # Core documentation comes from a perl, and a mirror holds no perl.
    return 'missing' if ( $info->dist() // q{} ) eq 'perl';

    my ( $status, $docs ) = ( 'unsupported', [] );
    if ( $path =~ $TAR_ARCHIVE ) {
        my $file = eval { $self->fetch( $root, "authors/id/$path" ) };
        if ( !defined $file ) {
            return 'missing' if !$@;
            $status = "error: $@";
        }
        else {
            my $partial;
            ( $docs, $partial ) = eval { $self->docs_from_tarball($file) };
            $status =
                !$docs           ? "error: $@"
              : defined $partial ? "partial: $partial"
              : @{$docs}         ? 'ok'
              :                    'empty';
            unlink $file if $root =~ m{\A https?://}x;
        }
    }
    $status =~ s/\s+\z//x;
    $self->{index}->add_archive(
        source  => $name,
        path    => $path,
        dist    => $info->dist(),
        version => $info->version(),
        author  => $info->cpanid(),
        status  => $status,
        docs    => $docs // [],
    );
    $self->{log}->("$status $name $path");
    return $status;
}

# Index the documentation of a perl: the .pm and .pod files under its library
# directories, such as its privlib and archlib.  The perl is one archive of
# the source core, named by its label.  If the index holds that label, nothing
# is read; another label of core is removed.
# @param   dirs   ArrayRef[Str]  the directories, by default the privlib and
#   archlib of the perl that runs this
# @param   label  Str  the name of the archive, by default perl-$^V
# @returns Str  the status: ok, present, or empty
# @example $ingest->ingest_core( dirs => [ $Config{privlibexp} ], label => 'perl-5.40.0' );
sub ingest_core {
    my ( $self, %args ) = @_;
    my $index = $self->{index};
    my @dirs  = @{ $args{dirs} // [] };
    if ( !@dirs ) {
        require Config;
        @dirs = grep { defined && $_ ne q{} } @Config::Config{qw{privlibexp archlibexp}};
    }
    my $label = $args{label} // "perl-$^V" =~ s/-v/-/xr;

    my $have = $index->archives('core');
    return 'present' if exists $have->{$label};
    foreach my $old ( keys %{$have} ) {
        $index->remove_archive( 'core', $old );
    }

    # A directory inside another, as archlib often is inside privlib, is read
    # once, with names relative to itself.
    my %listed;
    foreach my $dir (@dirs) {
        $listed{ File::Spec->canonpath($dir) } = 1;
    }
    my %docs;
    foreach my $dir ( sort keys %listed ) {
        find(
            {
                no_chdir => 1,
                wanted   => sub {
                    my $file = $File::Find::name;
                    if ( -d $file ) {
                        $File::Find::prune = 1 if $file ne $dir && $listed{ File::Spec->canonpath($file) };
                        return;
                    }
                    return if $file !~ m/\.(?:pm|pod) \z/x || ( -s $file // 0 ) > $self->{max_file_size};
                    my $rel = File::Spec->abs2rel( $file, $dir );
                    ( my $module = $rel ) =~ s{\A pod/}{}x;
                    $module =~ s/\.(?:pm|pod) \z//x;
                    $module = join q{::}, File::Spec->splitdir($module);
                    add_doc( \%docs, doc_from_source( $rel, slurp($file), $module ) );
                },
            },
            $dir,
        );
    }

    my $status = %docs ? 'ok' : 'empty';
    $index->add_archive(
        source  => 'core',
        path    => $label,
        dist    => 'perl',
        version => $label =~ s/\A perl-//xr,
        status  => $status,
        docs    => [ @docs{ sort keys %docs } ],
    );
    $self->{log}->( "$status core $label: " . scalar( keys %docs ) . ' documents' );
    return $status;
}

# Read a whole file as bytes.
# @param   file  Str  the path
# @returns Str  its content
# @throws  when it cannot be opened
# @example my $bytes = Perldoc::Index::Ingest::slurp($file);
sub slurp {
    my ($file) = @_;
    open( my $fh, '<:raw', $file ) or die "Cannot open $file: $!\n";
    local $/ = undef;
    my $content = <$fh>;
    close $fh or die "Cannot close $file: $!\n";
    return $content;
}

1;

=head1 SYNOPSIS

    use Perldoc::Index;
    use Perldoc::Index::Ingest;

    my $index  = Perldoc::Index->new( path => '/path/to/index.sqlite' );
    my $ingest = Perldoc::Index::Ingest->new( index => $index, log => sub { print "$_[0]\n" } );
    $ingest->ingest_source( name => 'cpan',    root => '/path/to/mirror' );
    $ingest->ingest_source( name => 'darkpan', root => 'https://cpan.test.test/darkpan' );
    $ingest->ingest_core();

=head1 DESCRIPTION

A source is anything with the layout of CPAN: F<modules/02packages.details.txt.gz>,
and the archives it names under F<authors/id/>.  A mirror of CPAN::Mini and a
darkpan of OrePAN2 both are.  The root of a source is a directory, or an http
or https URL that serves one.

Each run is incremental.  The index records each archive by its path under
F<authors/id/>, and the path holds the version, so an archive that the index
holds is never read again.  A new release has a new path: it goes in, and the
old release, which 02packages no longer names, comes out.

Each archive is data that nobody here has checked.  The ingest reads only the
regular files of a tarball whose names look like documentation, into memory.
It writes no file of the archive to disk, and runs none of its code.

=cut
