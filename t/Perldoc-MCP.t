#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aas';
no autovivification;

use Test2::V1 -i;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use Cpanel::JSON::XS ();
use File::Spec       ();
use File::Temp       ();

use Perldoc::Index;
use Perldoc::MCP;

my $tmp   = File::Temp->newdir();
my $json  = Cpanel::JSON::XS->new()->utf8()->canonical();
my $file  = File::Spec->catfile( $tmp->dirname(), 'index.sqlite' );
my $index = Perldoc::Index->new( path => $file );
$index->add_archive(
    source  => 'cpan',
    path    => 'A/AU/AUTHOR/Foo-Bar-1.0.tar.gz',
    dist    => 'Foo-Bar',
    version => '1.0',
    docs    => [
        {
            module   => 'Foo::Bar',
            file     => 'lib/Foo/Bar.pm',
            abstract => 'Frobnicate widgets',
            chunks   => [
                { level => 1, heading => 'NAME',           section => 'NAME',                     text => "NAME\n  Foo::Bar - Frobnicate widgets\n" },
                { level => 1, heading => 'METHODS',        section => 'METHODS',                  text => "METHODS\n" },
                { level => 2, heading => 'new(%args)',     section => 'METHODS > new(%args)',     text => "new(%args)\n  Makes a widget.\n" },
                { level => 3, heading => 'sprintf FORMAT', section => 'METHODS > sprintf FORMAT', text => "sprintf FORMAT\n  Formats.\n" },
                { level => 2, heading => 'frobnicate',     section => 'METHODS > frobnicate',     text => "frobnicate\n  Frobnicates the widget.\n" },
                { level => 1, heading => 'SEE ALSO',       section => 'SEE ALSO',                 text => "SEE ALSO\n  Widget\n" },
            ],
        },
    ],
);

# Send one request to a server, and return the decoded response.
sub rpc {
    my ( $server, $method, $params, $id ) = @_;
    my $line = $server->handle_line( $json->encode( { jsonrpc => '2.0', id => $id // 1, method => $method, ( $params ? ( params => $params ) : () ) } ) );
    return defined $line ? $json->decode($line) : undef;
}

# Call a tool, and return its text and whether it failed.
sub tool {
    my ( $server, $name, %args ) = @_;
    my $result = rpc( $server, 'tools/call', { name => $name, arguments => \%args } )->{result};
    return ( $result->{content}[0]{text}, $result->{isError} ? 1 : 0 );
}

my $server = Perldoc::MCP->new( index_path => $file );

subtest 'initialize' => sub {
    my $response = rpc( $server, 'initialize', { protocolVersion => '2025-06-18', capabilities => {} }, 7 );
    like(
        $response, { jsonrpc => '2.0', id => 7, result => { protocolVersion => '2025-06-18', capabilities => { tools => {} }, serverInfo => { name => 'perldoc-mcp' } } },
        'a version that the server speaks is echoed'
    );
    like( $response->{result}{instructions}, qr/before \s a \s web \s search/x, 'the instructions tell the model to use the tools first' );
    is(
        rpc( $server, 'initialize', { protocolVersion => '1999-01-01' } )->{result}{protocolVersion}, $Perldoc::MCP::PROTOCOL_VERSIONS[0],
        'another version gets the newest'
    );

    {
        no warnings 'once';
        local $Perldoc::MCP::VERSION = undef;
        is( rpc( $server, 'initialize', {} )->{result}{serverInfo}{version}, 'dev', 'a checkout has no version' );
        local $Perldoc::MCP::VERSION = version->parse('0.001');
        is( rpc( $server, 'initialize', {} )->{result}{serverInfo}{version}, '0.001', 'the version object of a build goes out as a string' );
    }
};

subtest 'JSON-RPC' => sub {
    is( $server->handle_line(qq({"jsonrpc":"2.0","method":"notifications/initialized"})), undef,                                           'a notification gets no answer' );
    is( $server->handle_line(qq({"jsonrpc":"2.0","id":3,"result":{}})),                   undef,                                           'nor does a response from the client' );
    is( rpc( $server, 'ping', undef, 'abc' ),                                             { jsonrpc => '2.0', id => 'abc', result => {} }, 'ping answers, with the id of the request' );
    like( $json->decode( $server->handle_line('not json') ),   { id => undef, error => { code => -32_700 } },                             'a line that is not JSON is a parse error' );
    like( $json->decode( $server->handle_line('[1]') ),        [ { error => { code => -32_600 } } ],                                      'a message that is not an object is invalid' );
    like( $json->decode( $server->handle_line('[]') ),         { error => { code => -32_600 } },                                          'so is an empty batch' );
    like( rpc( $server, 'resources/list' ),                    { id => 1, error => { code => -32_601, message => qr{resources/list}x } }, 'an unknown method is named' );
    like( rpc( $server, 'tools/call', { name => 'nope' }, 9 ), { id => 9, error => { code => -32_602, message => qr/nope/x } },           'so is an unknown tool' );

    my $batch = $json->decode( $server->handle_line(qq([{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","method":"notifications/x"},{"jsonrpc":"2.0","id":2,"method":"ping"}])) );
    is( [ map { $_->{id} } @{$batch} ], [ 1, 2 ], 'a batch gets a response for each request in it' );
};

subtest 'tools/list' => sub {
    my $tools = rpc( $server, 'tools/list' )->{result}{tools};
    is( [ map { $_->{name} } @{$tools} ], [qw{search_perldoc get_pod}], 'two tools' );
    foreach my $one ( @{$tools} ) {
        like( $one->{description}, qr/instead \s of \s web \s search/x, "$one->{name} says when to use it" );
    }
    is( [ map { $_->{inputSchema}{required} } @{$tools} ], [ ['query'], ['module'] ], 'each names what it requires' );
};

subtest 'search_perldoc' => sub {
    my ( $text, $error ) = tool( $server, 'search_perldoc', query => 'frobnicate' );
    is( $error, 0, 'a search succeeds' );
    my ($first) = split m/\n/x, $text;
    is( index( $first, 'Foo::Bar - METHODS > frobnicate - ' ), 0, 'a hit gives the module and the section' ) or diag $first;
    like( $first, qr/\[Frobnicates\]/x,                 'and a snippet that marks what matched' );
    like( $first, qr/\(Foo-Bar \s 1\.0, \s cpan\) \z/x, 'and the release' );
    is( [ tool( $server, 'search_perldoc', query => 'nosuchword' ) ], [ qq{No documentation matches "nosuchword".\n}, 0 ], 'no hit is not an error' );
    is( ( tool( $server, 'search_perldoc', query => 'widget', limit => 1 ) )[0]     =~ tr/\n//, 1, 'limit caps the hits' );
    is( ( tool( $server, 'search_perldoc', query => 'widget', limit => 'all' ) )[0] =~ tr/\n//, 4, 'a limit that is not a number is ignored' );
    is( [ tool( $server, 'search_perldoc', query => q{ } ) ], [ "search_perldoc needs a query\n", 1 ], 'an empty query is an error' );
};

subtest 'get_pod' => sub {
    my ( $text, $error ) = tool( $server, 'get_pod', module => ' foo::bar ' );
    is( $error,                                                                  0, 'a module is found, whatever its case and space' );
    is( index( $text, "Foo::Bar - Frobnicate widgets (Foo-Bar 1.0, cpan)\n\n" ), 0, 'with a header' );
    like( $text, qr/\n\n NAME \n .* SEE \s ALSO/x, 'and the whole text' );

    ($text) = tool( $server, 'get_pod', module => 'Foo::Bar', section => 'methods' );
    like( $text, qr/\n\n METHODS \n new .* sprintf .* frobnicate .* \z/sx, 'a section brings the sections under it' );
    unlike( $text, qr/SEE \s ALSO/x, 'and stops at the next one of its level' );

    is(
        ( tool( $server, 'get_pod', module => 'Foo::Bar', section => 'new' ) )[0] =~ s/\A [^\n]* \n\n//xr, "new(%args)\n  Makes a widget.\nsprintf FORMAT\n  Formats.\n",
        'a section matches the first word of its heading'
    );
    is(
        ( tool( $server, 'get_pod', module => 'Foo::Bar', section => 'METHODS > frobnicate' ) )[0] =~ s/\A [^\n]* \n\n//xr, "frobnicate\n  Frobnicates the widget.\n",
        'or its path'
    );

    ( $text, $error ) = tool( $server, 'get_pod', module => 'Foo::Bar', section => 'nope' );
    is(
        [ $text, $error ], [ qq{Foo::Bar has no section "nope".  Its sections are:\n  NAME\n  METHODS\n    new(%args)\n      sprintf FORMAT\n    frobnicate\n  SEE ALSO\n}, 1 ],
        'an unknown section is an error that lists the sections'
    );

    like( [ tool( $server, 'get_pod', module => 'No::Such' ) ], [ qr/\A No \s documentation \s for \s No::Such .* search_perldoc/x, 1 ], 'an unknown module points at the search' );

    local $Perldoc::MCP::MAX_POD_CHARS = 60;
    ($text) = tool( $server, 'get_pod', module => 'Foo::Bar' );
    like( $text, qr/\A .{60} \n\n \[Cut \s at \s 60 \s characters/x, 'a long document is cut' );
    like( $text, qr/\] \n \s\sNAME \n .* SEE \s ALSO \n \z/x,        'and lists its sections' );
};

subtest 'no index' => sub {
    my $missing = Perldoc::MCP->new( index_path => File::Spec->catfile( $tmp->dirname(), 'missing.sqlite' ) );
    is( rpc( $missing, 'initialize', {} )->{result}{serverInfo}{name}, 'perldoc-mcp', 'the server starts without an index' );
    my ( $text, $error ) = tool( $missing, 'get_pod', module => 'Foo::Bar' );
    is( $error, 1, 'a tool fails' );
    like( $text, qr/not \s available: \s No \s index \s at/x, 'and says why' );
    like( $text, qr/perldoc-index .* PERLDOC_MCP_INDEX/x,     'and how to build an index' );

    Perldoc::Index->new( path => $missing->{index_path} );
    is( ( tool( $missing, 'get_pod', module => 'Foo::Bar' ) )[1], 1, 'an index built later is opened at the next call' );
    like( ( tool( $missing, 'get_pod', module => 'Foo::Bar' ) )[0], qr/No \s documentation \s for/x, 'and read' );
};

subtest 'run' => sub {
    my $input = qq({"jsonrpc":"2.0","id":1,"method":"ping"}\n\n{"jsonrpc":"2.0","method":"notifications/initialized"}\n{"jsonrpc":"2.0","id":2,"method":"ping"}\n);
    open( my $in, '<', \$input ) or die "Cannot read a string: $!\n";
    my $output = q{};
    open( my $out, '>', \$output ) or die "Cannot write a string: $!\n";
    is( $server->run( $in, $out ), 0, 'run returns 0 when the input ends' );
    close $in  or die "Cannot close a string: $!\n";
    close $out or die "Cannot close a string: $!\n";

    my @ids;
    foreach my $line ( split m/\n/x, $output ) {
        push @ids, $json->decode($line)->{id};
    }
    is( \@ids, [ 1, 2 ], 'one line out for each request, and none for a blank line or a notification' );
};

done_testing;
