#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aas';

use Test2::V1 -i;
use Test2::Plugin::NoWarnings;
use Test2::Plugin::UTF8;
use FindBin::libs;
use File::Temp ();
use File::Spec ();

use Perldoc::Index;

my $tmp = File::Temp->newdir();

# A doc, as Perldoc::Index::Ingest makes them, with one chunk for each heading.
sub doc {
    my ( $module, %sections ) = @_;
    return {
        module   => $module,
        file     => "lib/$module.pm",
        abstract => "About $module",
        chunks   => [ map { { level => 1, heading => $_, section => $_, text => "$_\n  $sections{$_}\n" } } sort keys %sections ],
    };
}

sub new_index {
    my ($name) = @_;
    return Perldoc::Index->new( path => File::Spec->catfile( $tmp->dirname(), $name ) );
}

subtest 'default_path' => sub {
    local $ENV{PERLDOC_MCP_INDEX} = '/bogus/named.sqlite';
    is( Perldoc::Index->default_path(), '/bogus/named.sqlite', 'PERLDOC_MCP_INDEX names the index' );
    local $ENV{PERLDOC_MCP_INDEX} = q{};
    local $ENV{XDG_DATA_HOME}     = '/bogus/data';
    is( Perldoc::Index->default_path(), '/bogus/data/perldoc-mcp/index.sqlite', 'an empty PERLDOC_MCP_INDEX falls back to XDG_DATA_HOME' );
    local $ENV{XDG_DATA_HOME} = undef;
    local $ENV{HOME}          = '/bogus/home';
    is( Perldoc::Index->default_path(), '/bogus/home/.local/share/perldoc-mcp/index.sqlite', 'with no XDG_DATA_HOME, under ~/.local/share' );
};

subtest 'new' => sub {
    my $missing = File::Spec->catfile( $tmp->dirname(), 'missing.sqlite' );
    like( dies { Perldoc::Index->new( path => $missing, readonly => 1 ) }, qr/\A No \s index \s at /x, 'a read-only open needs the file' );
    ok( !-e $missing, 'and does not create it' );

    my $nested = File::Spec->catfile( $tmp->dirname(), qw{a b index.sqlite} );
    ok( Perldoc::Index->new( path => $nested ),                'a writable open makes the directories' );
    ok( Perldoc::Index->new( path => $nested, readonly => 1 ), 'and the file then opens read-only' );

    my $index = new_index('old.sqlite');
    $index->{dbh}->do(q{UPDATE meta SET value = '0' WHERE key = 'schema_version'});
    like( dies { new_index('old.sqlite') }, qr/has \s schema \s 0 .* Rebuild/x, 'an index of another schema is refused' );

    my $other = File::Spec->catfile( $tmp->dirname(), 'other.sqlite' );
    DBI->connect("dbi:SQLite:dbname=$other")->do('CREATE TABLE x (y)');
    like( dies { Perldoc::Index->new( path => $other, readonly => 1 ) }, qr/is \s not \s a \s perldoc-mcp \s index/x, 'a database that is not an index is refused' );
};

subtest 'add_archive and remove_archive' => sub {
    my $index = new_index('archives.sqlite');
    is(
        $index->add_archive( source => 'cpan', path => 'A/AU/AUTHOR/Foo-1.0.tar.gz', dist => 'Foo', version => '1.0', docs => [ doc( 'Foo', NAME => 'Foo - x', SYNOPSIS => 'use Foo;' ) ] ),
        2, 'it counts the chunks it adds'
    );
    $index->add_archive( source => 'cpan', path => 'A/AU/AUTHOR/Empty-1.0.tar.gz', status => 'empty' );
    is( $index->archives('cpan'),    { 'A/AU/AUTHOR/Foo-1.0.tar.gz' => 'ok', 'A/AU/AUTHOR/Empty-1.0.tar.gz' => 'empty' }, 'archives gives each path and its status' );
    is( $index->archives('darkpan'), {},                                                                                  'and only of the source asked for' );

    $index->add_archive( source => 'cpan', path => 'A/AU/AUTHOR/Foo-1.0.tar.gz', dist => 'Foo', docs => [ doc( 'Foo', NAME => 'replaced' ) ] );
    is( $index->stats(), { archives => 2, docs => 1, chunks => 1 }, 'adding the same path again replaces it' );

    ok( $index->remove_archive( 'cpan',  'A/AU/AUTHOR/Foo-1.0.tar.gz' ), 'remove_archive says when it removed one' );
    ok( !$index->remove_archive( 'cpan', 'A/AU/AUTHOR/Foo-1.0.tar.gz' ), 'and when there was none' );
    is( $index->stats(),            { archives => 1, docs => 0, chunks => 0 }, 'its docs and chunks go with it' );
    is( $index->search('replaced'), [],                                        'and the search no longer finds them' );

    like( dies { $index->add_archive( source => 'cpan', path => undef ) }, qr/NOT \s NULL/x, 'a failed add dies' );
    is( $index->stats()->{archives}, 1, 'and leaves nothing behind' );
};

subtest 'search' => sub {
    my $index = new_index('search.sqlite');
    $index->add_archive(
        source => 'cpan', path => 'A/AU/AUTHOR/Foo-Bar-1.0.tar.gz', dist => 'Foo-Bar', version => '1.0',
        docs   => [ doc( 'Foo::Bar', NAME => 'Foo::Bar - widgets', METHODS => 'frobnicate the widget' ) ]
    );
    $index->add_archive(
        source => 'cpan', path => 'A/AU/AUTHOR/Widget-1.0.tar.gz', dist => 'Widget', version => '1.0',
        docs   => [ doc( 'Widget', NAME => 'Widget - widget widget widget widgets', DESCRIPTION => 'frobnicate frobnicate frobnicate widget' ) ]
    );
    $index->add_archive(
        source => 'core', path => 'perl-5.40.0', dist => 'perl',
        docs   => [ doc( 'perl5400delta', NAME => 'frobnicate frobnicate frobnicate frobnicate widget' ) ]
    );

    my $hits = $index->search( 'frobnicate widget', 10 );
    is( [ map { $_->{module} } @{$hits} ], [qw{Widget Foo::Bar perl5400delta}], 'bm25 ranks the hits, and a perldelta comes last' );
    like( $hits->[0], { section => 'DESCRIPTION', dist => 'Widget', version => '1.0', source => 'cpan', snippet => qr/\[frobnicate\]/x }, 'a hit has its section, its release and a snippet' );

    is( $index->search( 'Foo::Bar frobnicate', 10 )->[0]{module},                    'Foo::Bar',                                                        'a module that the query names ranks first' );
    is( [ map { $_->{module} } @{ $index->search( 'frobnicate nosuchword', 10 ) } ], bag { item 'Widget'; item 'Foo::Bar'; item 'perl5400delta'; end }, 'if no chunk has every word, any word matches' );
    is( scalar @{ $index->search( 'frobnicate', 1 ) },                               1,                                                                 'limit caps the hits' );
    is( $index->search( 'NOT AND ( "* ^', 10 ),                                      [],                                                                'FTS5 syntax in the query is read as words, not as syntax' );
    is( $index->search( '!!!', 10 ),                                                 [],                                                                'a query with no words finds nothing' );
};

subtest 'search ranks a sub of core that the query names first' => sub {
    my $index = new_index('core-rank.sqlite');
    $index->add_archive(
        source => 'cpan', path => 'A/AU/AUTHOR/Formatter-1.0.tar.gz', dist => 'Formatter', version => '1.0',
        docs   => [ doc( 'Formatter', DESCRIPTION => 'sprintf sprintf sprintf with vectors and a vector flag, flag, flag' ) ]
    );
    $index->add_archive(
        source => 'core', path => 'perl-5.40.0', dist => 'perl',
        docs   => [ doc( 'perlfunc', 'sprintf FORMAT, LIST' => 'formats; see the vector flag for vectors' ) ]
    );
    $index->add_archive(
        source => 'cpan', path => 'A/AU/AUTHOR/HTTP-Request-1.0.tar.gz', dist => 'HTTP-Request', version => '1.0',
        docs   => [ doc( 'HTTP::Request', METHODS => 'an http request' ), doc( 'http', NAME => 'an http request' ) ]
    );

    is( $index->search( 'sprintf vectors flag', 10 )->[0]{module}, 'perlfunc',      'a sub of core that the query names comes before a closer match on CPAN' );
    is( $index->search( 'vectors flag',         10 )->[0]{module}, 'Formatter',     'and bm25 decides when the query names no sub' );
    is( $index->search( 'http request',         10 )->[0]{module}, 'HTTP::Request', 'a page on CPAN whose name is a lowercase word is not taken for a module that the query names' );
};

subtest 'get_doc' => sub {
    my $index = new_index('get.sqlite');
    $index->add_archive( source => 'cpan',    path => 'A/AU/AUTHOR/Foo-2.0.tar.gz', dist => 'Foo', version => '2.0', docs => [ doc( 'Foo', NAME => 'from cpan' ) ] );
    $index->add_archive( source => 'darkpan', path => 'B/BB/BOB/Foo-9.0.tar.gz',    dist => 'Foo', version => '9.0', docs => [ doc( 'Foo', NAME => 'from darkpan' ) ] );
    $index->add_archive(
        source => 'cpan', path => 'A/AU/AUTHOR/Bundle-1.0.tar.gz', dist => 'Bundle', version => '1.0',
        docs   => [ doc( 'Foo', NAME => 'bundled copy' ), doc( 'foo', NAME => 'lower case' ) ]
    );

    is( $index->get_doc('Foo')->{dist}, 'Bundle', 'with no 02packages, the archive indexed last wins' );
    $index->set_packages( 'cpan', [ [qw{Foo 2.0 A/AU/AUTHOR/Foo-2.0.tar.gz}] ] );
    my $doc = $index->get_doc('Foo');
    like(
        $doc, { module => 'Foo', abstract => 'About Foo', dist => 'Foo', version => '2.0', source => 'cpan', path => 'A/AU/AUTHOR/Foo-2.0.tar.gz' },
        'the archive that 02packages maps the module to wins'
    );
    is( $doc->{chunks},                   [ { level => 1, heading => 'NAME', section => 'NAME', body => "NAME\n  from cpan\n" } ], 'with its chunks, in order' );
    is( $index->get_doc('FOO')->{module}, 'Foo',                                                                                   'case does not matter when no module matches exactly' );
    is( $index->get_doc('foo')->{module}, 'foo',                                                                                   'and an exact match wins over another case' );
    is( $index->get_doc('Nope'),          undef,                                                                                   'an unknown module has no doc' );
};

done_testing;
