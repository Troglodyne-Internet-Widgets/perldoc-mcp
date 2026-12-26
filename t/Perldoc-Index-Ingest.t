#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aas';

use Test2::V1 -i;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use File::Copy qw{copy};
use File::Path qw{make_path};
use File::Spec ();
use File::Temp ();
use Test::MockModule;

use Test::Perldoc::Fixtures qw{make_tarball make_packages module_source};
use Perldoc::Index;
use Perldoc::Index::Ingest;

my $tmp = File::Temp->newdir();

sub path_in {
    my (@parts) = @_;
    return File::Spec->catfile( $tmp->dirname(), @parts );
}

# The doc of each module, or undef.
sub docs_of {
    my ( $index, @modules ) = @_;
    my @docs;
    foreach my $module (@modules) {
        push @docs, scalar $index->get_doc($module);
    }
    return @docs;
}

# A mirror at root with Foo-Bar at the version given, and a zip, and perl.
sub make_mirror {
    my ( $root, $version ) = @_;
    my $foo = "A/AU/AUTHOR/Foo-Bar-$version.tar.gz";
    make_tarball(
        File::Spec->catfile( $root, 'authors', 'id', split m{/}x, $foo ),
        "Foo-Bar-$version",
        {
            'lib/Foo/Bar.pm'    => module_source( 'Foo::Bar', "version $version" ),
            'lib/Foo/Bar.pod'   => "=head1 NAME\n\nFoo::Bar - the .pod wins\n\n=cut\n",
            'lib/Foo/NoPod.pm'  => "package Foo::NoPod;\n1;\n",
            't/lib/Helper.pm'   => module_source( 'Helper', 'testing' ),
            '.hidden/Hidden.pm' => module_source( 'Hidden', 'hiding' ),
            'bin/foo-tool'      => "#!perl\n\n=head1 NAME\n\nfoo-tool - runs Foo\n\n=cut\n",
            'Makefile.PL'       => "die 'never run';\n",
            '../Escape.pm'      => module_source( 'Escape', 'escaping' ),
        },
        { 'lib/Foo/Link.pm' => '/bogus/target.pm' },
    );
    make_packages(
        $root,
        [
            [ 'Foo::Bar', $version, $foo ],
            [qw{Zipped 1.0 A/AU/AUTHOR/Zipped-1.0.zip}],
            [ 'Config', undef, 'X/XX/XXX/perl-5.40.0.tar.gz' ],
            [qw{Gone 1.0 A/AU/AUTHOR/Gone-1.0.tar.gz}],
            [qw{Evil 1.0 ../../etc/Evil-1.0.tar.gz}],
        ],
    );
    return $foo;
}

subtest 'valid_archive_path' => sub {
    ok( Perldoc::Index::Ingest::valid_archive_path('A/AU/AUTHOR/Foo-1.0.tar.gz'),     'an archive of an author' );
    ok( Perldoc::Index::Ingest::valid_archive_path('A/AU/AUTHOR/sub/Foo-1.0.tar.gz'), 'an archive in a directory of an author' );
    ok( !Perldoc::Index::Ingest::valid_archive_path('A/AU/AUTHOR/../../x.tar.gz'),    'no part may be ..' );
    ok( !Perldoc::Index::Ingest::valid_archive_path('A/AU/AUTHOR/./x.tar.gz'),        'or .' );
    ok( !Perldoc::Index::Ingest::valid_archive_path('A/AU/AUTHOR//x.tar.gz'),         'or empty' );
    ok( !Perldoc::Index::Ingest::valid_archive_path('/A/AU/AUTHOR/x.tar.gz'),         'it is relative' );
    ok( !Perldoc::Index::Ingest::valid_archive_path('a/au/author/x.tar.gz'),          'under the hash of the author' );
    ok( !Perldoc::Index::Ingest::valid_archive_path(undef),                           'and defined' );
};

subtest 'wanted_file' => sub {
    is( Perldoc::Index::Ingest::wanted_file('Foo-1.0/lib/Foo.pm'),      'lib/Foo.pm', 'a module under lib/' );
    is( Perldoc::Index::Ingest::wanted_file('./Foo-1.0/Foo.pod'),       'Foo.pod',    'a .pod at the top' );
    is( Perldoc::Index::Ingest::wanted_file('Foo-1.0/script/foo'),      'script/foo', 'a script' );
    is( Perldoc::Index::Ingest::wanted_file('Foo-1.0/t/lib/X.pm'),      undef,        'not a module of the tests' );
    is( Perldoc::Index::Ingest::wanted_file('Foo-1.0/inc/Module.pm'),   undef,        'or a bundled one' );
    is( Perldoc::Index::Ingest::wanted_file('Foo-1.0/bundled/D/X.pm'),  undef,        'under bundled/ too' );
    is( Perldoc::Index::Ingest::wanted_file('Foo-1.0/.git/X.pm'),       undef,        'or a hidden one' );
    is( Perldoc::Index::Ingest::wanted_file('Foo-1.0/README.pod'),      undef,        'or a README' );
    is( Perldoc::Index::Ingest::wanted_file('Foo-1.0/bin/x.sh'),        undef,        'or a shell script' );
    is( Perldoc::Index::Ingest::wanted_file('Foo-1.0/Makefile.PL'),     undef,        'or Makefile.PL' );
    is( Perldoc::Index::Ingest::wanted_file('Foo-1.0/lib/Foo.pm.orig'), undef,        'or another extension' );
    is( Perldoc::Index::Ingest::wanted_file('../Escape.pm'),            undef,        'or a path that leaves the archive' );
    is( Perldoc::Index::Ingest::wanted_file('Foo-1.0/lib/../../X.pm'),  undef,        'anywhere in it' );
};

subtest 'read_packages' => sub {
    my $root = path_in('packages');
    my @rows = ( [qw{Foo 1.0 A/AU/AUTHOR/Foo-1.0.tar.gz}], [ 'Bar', undef, 'B/BB/BOB/Bar-2.tgz' ] );
    my $file = make_packages( $root, \@rows );
    is(
        Perldoc::Index::Ingest::read_packages($file), \@rows,
        'each line after the header, with an undef version as undef'
    );
    like( dies { Perldoc::Index::Ingest::read_packages( path_in('nope.gz') ) }, qr/\A Cannot \s read/x, 'a missing file dies' );
};

subtest 'ingest_source from a directory' => sub {
    my $root  = path_in('mirror');
    my $old   = make_mirror( $root, '1.0' );
    my $index = Perldoc::Index->new( path => path_in('dir.sqlite') );
    my @log;
    my $ingest = Perldoc::Index::Ingest->new( index => $index, log => sub { push @log, $_[0] } );

    is(
        $ingest->ingest_source( name => 'cpan', root => $root ), { added => 2, removed => 0, failed => 0, missing => 2 },
        'the tarball and the zip go in; perl and an archive the mirror lacks do not; an unsafe path is not tried'
    );
    is( $index->archives('cpan'), { $old => 'ok', 'A/AU/AUTHOR/Zipped-1.0.zip' => 'unsupported' }, 'each with its status' );

    my $doc = $index->get_doc('Foo::Bar');
    like(
        $doc, { dist => 'Foo-Bar', version => '1.0', source => 'cpan', file => 'lib/Foo/Bar.pod', abstract => 'the .pod wins' },
        'when a .pm and a .pod document one module, the .pod is kept'
    );
    like( $index->get_doc('foo-tool'), { file => 'bin/foo-tool', abstract => 'runs Foo' }, 'a script with POD is documented' );
    is(
        [ docs_of( $index, qw{Foo::NoPod Helper Hidden Escape Foo::Link} ) ], [ (undef) x 5 ],
        'no doc for a file without POD, a test, a hidden file, a path outside the archive, or a link'
    );
    ok( scalar( grep { m/\A ok \s cpan \s \Q$old\E/x } @log ), 'the log names each archive with its status' );

    is(
        $ingest->ingest_source( name => 'cpan', root => $root ), { added => 0, removed => 0, failed => 0, missing => 2 },
        'a second run reads nothing that the index holds'
    );

    my $new = make_mirror( $root, '1.1' );
    is(
        $ingest->ingest_source( name => 'cpan', root => $root ), { added => 1, removed => 1, failed => 0, missing => 2 },
        'a new release goes in, and the old one comes out'
    );
    is( $index->get_doc('Foo::Bar')->{version},      '1.1',                                  'so the doc is of the new release' );
    is( [ sort keys %{ $index->archives('cpan') } ], [ $new, 'A/AU/AUTHOR/Zipped-1.0.zip' ], 'and the old archive is gone' );

    like(
        dies { $ingest->ingest_source( name => 'cpan', root => path_in('empty') ) }, qr/has \s no \s modules\/02packages/x,
        'a source with no 02packages dies'
    );
};

subtest 'ingest_archive records an archive it cannot read' => sub {
    my $root = path_in('broken');
    my $path = 'A/AU/AUTHOR/Broken-1.0.tar.gz';
    my $file = File::Spec->catfile( $root, 'authors', 'id', split m{/}x, $path );
    make_path( File::Spec->catdir( $root, qw{authors id A AU AUTHOR} ) );
    open( my $fh, '>', $file ) or die "Cannot write $file: $!\n";
    print {$fh} "this is not a tarball\n";
    close $fh or die "Cannot close $file: $!\n";

    my $index  = Perldoc::Index->new( path => path_in('broken.sqlite') );
    my $ingest = Perldoc::Index::Ingest->new( index => $index );
    like( $ingest->ingest_archive( 'cpan', $root, $path ), qr/\A error: \s Cannot \s read/x, 'the status says why' );
    like( $index->archives('cpan')->{$path},               qr/\A error:/x,                   'and the index keeps it, so the next run does not try again' );
};

subtest 'ingest_archive keeps what it read before junk after the end of a tar' => sub {
    my $root = path_in('junk');
    my $path = 'A/AU/AUTHOR/Junk-1.0.tar';
    my $file = File::Spec->catfile( $root, 'authors', 'id', split m{/}x, $path );
    make_path( File::Spec->catdir( $root, qw{authors id A AU AUTHOR} ) );

    # An old tar padded its last record with what its buffer held, after the
    # two zero blocks that end the archive: here a stale header, whose data
    # the archive does not have.
    my $tar = Archive::Tar->new();
    $tar->add_data( 'Junk-1.0/lib/Junk.pm', module_source( 'Junk', 'junking' ) );
    my $bytes = $tar->write();
    open( my $fh, '>:raw', $file ) or die "Cannot write $file: $!\n";
    print {$fh} $bytes . substr( $bytes, 0, 512 );
    close $fh or die "Cannot close $file: $!\n";

    my $index  = Perldoc::Index->new( path => path_in('junk.sqlite') );
    my $ingest = Perldoc::Index::Ingest->new( index => $index );
    like(
        $ingest->ingest_archive( 'cpan', $root, $path ), qr/\A partial: \s Cannot \s read .* missing \s data/x,
        'the status says that the read stopped early, and why'
    );
    like( $index->get_doc('Junk'), { file => 'lib/Junk.pm' }, 'and the doc read before the junk is kept' );
};

subtest 'fetch over HTTP' => sub {
    my $mirror = path_in('http-mirror');
    make_mirror( $mirror, '2.0' );
    my %status;
    my $http = Test::MockModule->new('HTTP::Tiny');
    $http->redefine(
        mirror => sub {
            my ( $self, $url, $local ) = @_;
            my $prefix = 'https://cpan.test.test/darkpan/';
            return { success => 0, status => 400, reason => 'Bad URL' } if index( $url, $prefix ) != 0;
            my $rel = substr $url, length $prefix;
            return { success => 0, status => $status{$rel}, reason => 'Gone', content => 'refused' } if $status{$rel};
            my $file = File::Spec->catfile( $mirror, split m{/}x, $rel );
            return { success => 0, status => 404, reason => 'Not Found' } if !-e $file;
            copy( $file, $local ) or die "Cannot copy $file: $!\n";
            return { success => 1, status => 200, reason => 'OK' };
        },
    );

    my $index  = Perldoc::Index->new( path => path_in('http.sqlite') );
    my $ingest = Perldoc::Index::Ingest->new( index => $index );
    my $root   = 'https://cpan.test.test/darkpan';
    is(
        $ingest->ingest_source( name => 'darkpan', root => "$root/" ), { added => 2, removed => 0, failed => 0, missing => 2 },
        'a source at a URL is read as one on disk is, and a 404 is a missing archive'
    );
    is( $index->get_doc('Foo::Bar')->{source}, 'darkpan', 'under the name given to the source' );

    my $path = 'A/AU/AUTHOR/Foo-Bar-2.0.tar.gz';
    $status{"authors/id/$path"} = 599;
    like(
        $ingest->ingest_archive( 'darkpan', $root, $path ), qr/the \s request \s did \s not \s complete: \s refused/x,
        'a request that got no answer says so'
    );
    $status{"authors/id/$path"} = 500;
    like( $ingest->ingest_archive( 'darkpan', $root, $path ), qr/the \s server \s answered \s 500/x, 'an answer of the server says so' );
};

subtest 'ingest_core' => sub {
    my $priv = path_in( 'perl', 'lib' );
    my $arch = File::Spec->catdir( $priv, 'x86_64-linux' );
    make_path( File::Spec->catdir( $priv, 'pod' ), File::Spec->catdir( $priv, 'Some' ), $arch );
    my %files = (
        File::Spec->catfile( $priv, 'pod', 'perlfake.pod' ) => "=head1 NAME\n\nperlfake - Fake builtins\n\n=head1 DESCRIPTION\n\nWords.\n",
        File::Spec->catfile( $priv, 'Some', 'Mod.pm' )      => module_source( 'Some::Mod', 'core things' ),
        File::Spec->catfile( $arch, 'Arch.pm' )             => module_source( 'Arch', 'arch things' ),
    );
    foreach my $file ( keys %files ) {
        open( my $fh, '>', $file ) or die "Cannot write $file: $!\n";
        print {$fh} $files{$file};
        close $fh or die "Cannot close $file: $!\n";
    }

    my $index  = Perldoc::Index->new( path => path_in('core.sqlite') );
    my $ingest = Perldoc::Index::Ingest->new( index => $index );
    is( $ingest->ingest_core( dirs => [ $priv, $arch ], label => 'perl-5.99.0' ), 'ok', 'the library of a perl goes in' );
    is(
        [ map { $_ ? $_->{module} : () } docs_of( $index, qw{perlfake Some::Mod Arch x86_64-linux::Arch} ) ], [qw{perlfake Some::Mod Arch}],
        'a page under pod/ is named for its file, and a module under archlib for its path there'
    );
    like( $index->get_doc('perlfake'), { dist => 'perl', version => '5.99.0', source => 'core', abstract => 'Fake builtins' }, 'as release perl of source core' );

    is( $ingest->ingest_core( dirs => [$priv], label => 'perl-5.99.0' ), 'present', 'the same label is not read again' );
    is( $ingest->ingest_core( dirs => [$priv], label => 'perl-5.99.1' ), 'ok',      'a new label is' );
    is( [ keys %{ $index->archives('core') } ], ['perl-5.99.1'], 'and replaces the old one' );
};

done_testing;
