#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aas';

use Test2::V1 -i;
use FindBin::libs;
use FindBin          qw{$Bin};
use Capture::Tiny    qw{capture};
use Cpanel::JSON::XS ();
use File::Spec       ();
use File::Temp       ();
use IPC::Run3        qw{run3};

use Test::Perldoc::Fixtures qw{make_tarball make_packages module_source};

my $root = File::Spec->catdir( $Bin, File::Spec->updir() );
my $tmp  = File::Temp->newdir();

ok( lives { require( File::Spec->catfile( $root, 'bin', 'perldoc-index' ) ) }, 'perldoc-index loads as a module' ) or diag $@;
ok( lives { require( File::Spec->catfile( $root, 'bin', 'perldoc-mcp' ) ) },   'perldoc-mcp loads as a module' )   or diag $@;

subtest 'perldoc-index' => sub {
    my $mirror = File::Spec->catdir( $tmp->dirname(), 'mirror' );
    my $path   = 'A/AU/AUTHOR/Foo-1.0.tar.gz';
    make_tarball( File::Spec->catfile( $mirror, 'authors', 'id', split m{/}x, $path ), 'Foo-1.0', { 'lib/Foo.pm' => module_source( 'Foo', 'things' ) } );
    make_packages( $mirror, [ [ 'Foo', '1.0', $path ] ] );
    my $index = File::Spec->catfile( $tmp->dirname(), 'index.sqlite' );

    my ( $out, $err, $exit ) = capture { Perldoc::Index::Bin::main( '--index', $index, '--source', "cpan=$mirror" ) };
    is( $exit, 0, 'a run over a source succeeds' )                          or diag $err;
    ok( index( $out, "ok cpan $path\n" ) >= 0, 'and reports each archive' ) or diag $out;
    like( $out, qr/^cpan: \s 1 \s added, \s 0 \s removed/mx, 'and the counts of the source' );
    like( $out, qr/1 \s archives, \s 1 \s documents/x,       'and the totals of the index' );

    ( $out, $err, $exit ) = capture { Perldoc::Index::Bin::main( '--index', $index, qw{--quiet --source}, 'cpan=' . File::Spec->catdir( $tmp->dirname(), 'nope' ) ) };
    is( $exit, 1, 'a source that fails makes the exit code 1' );
    like( $err, qr/Source \s cpan \s failed: .* no \s modules\/02packages/x, 'and says why' );

    ( undef, $err, $exit ) = capture { Perldoc::Index::Bin::main( '--index', $index, '--source', 'no-equals-sign' ) };
    is( [ $exit, $err =~ m/NAME=DIR \s or \s NAME=URL/x ? 1 : 0 ], [ 2, 1 ], 'a --source that is not NAME=ROOT is refused' );
    ( undef, undef, $exit ) = capture { Perldoc::Index::Bin::main( '--index', $index ) };
    is( $exit, 2, 'so is a run with nothing to index' );
};

subtest 'perldoc-mcp over stdio' => sub {
    skip_all 'RELEASE_TESTING is not set' if !$ENV{RELEASE_TESTING};
    my $json  = Cpanel::JSON::XS->new()->utf8();
    my $input = join "\n",
      q({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}),
      q({"jsonrpc":"2.0","method":"notifications/initialized"}),
      q({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_pod","arguments":{"module":"Foo"}}}), q{};
    my $missing = File::Spec->catfile( $tmp->dirname(), 'missing.sqlite' );
    run3( [ $^X, '-I' . File::Spec->catdir( $root, 'lib' ), File::Spec->catfile( $root, 'bin', 'perldoc-mcp' ), '--index', $missing ], \$input, \my $out, \my $err );
    is( $? >> 8, 0, 'the server exits 0 when its input ends' ) or diag $err;
    my @responses;

    foreach my $line ( split m/\n/x, $out ) {
        push @responses, $json->decode($line);
    }
    is( [ map { $_->{id} } @responses ], [ 1, 2 ], 'it answers each request on standard output, and nothing else' );
    like( $responses[1]{result}, { isError => T(), content => [ { text => qr/No \s index \s at/x } ] }, 'without an index, a tool says so and the server keeps running' );
};

done_testing;
