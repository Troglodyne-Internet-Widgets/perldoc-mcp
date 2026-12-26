#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aas';
no autovivification;

use Test2::V1 -i;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use HTTP::Request::Common qw{POST};
use HTTP::Request         ();
use Plack::Test           ();
use Test::MockModule      qw{strict};

use Perldoc::MCP;
use Perldoc::MCP::PSGI;

my $ping   = '{"jsonrpc":"2.0","id":1,"method":"ping"}';
my $answer = '{"id":1,"jsonrpc":"2.0","result":{}}';

# The server answers each body from the table, and records what it was given.
my @given;
my %answers = ( $ping => $answer );
my $mcp     = Test::MockModule->new('Perldoc::MCP');
$mcp->redefine( handle_line => sub { my ( undef, $line ) = @_; push @given, $line; return $answers{$line} } );

my $app    = Perldoc::MCP::PSGI->new( origins => ['https://ok.test.test'], max_body => 64 )->to_app();
my $client = Plack::Test->create($app);

sub post_json {
    my ( $body, @headers ) = @_;
    return $client->request( POST '/', 'Content-Type' => 'application/json', @headers, Content => $body );
}

subtest 'call answers a POST with the JSON of the server' => sub {
    @given = ();
    my $res = post_json($ping);
    is( $res->code,                   200,                'a request gets 200' );
    is( $res->header('Content-Type'), 'application/json', 'as JSON' );
    is( $res->content,                $answer,            'the body is the answer of the server' );
    is( \@given,                      [$ping],            'the server got the body unchanged' );

    my $note = post_json('{"jsonrpc":"2.0","method":"notifications/initialized"}');
    is( $note->code,    202, 'a message with no answer gets 202' );
    is( $note->content, q{}, 'and no body' );
};

subtest 'call serves only POST' => sub {
    @given = ();
    foreach my $method (qw{GET DELETE PUT}) {
        my $res = $client->request( HTTP::Request->new( $method => '/' ) );
        is( $res->code,            405,    "$method gets 405" );
        is( $res->header('Allow'), 'POST', "and the response to $method names POST" );
    }
    is( \@given, [], 'the server answered none of them' );
};

subtest 'call refuses an Origin that the application does not list' => sub {
    @given = ();
    is( post_json( $ping, Origin => 'https://evil.test.test' )->code, 403, 'another origin gets 403' );
    is( \@given,                                                      [],  'and the server did not answer it' );
    is( post_json( $ping, Origin => 'https://ok.test.test' )->code,   200, 'a listed origin gets an answer' );
    is( post_json($ping)->code,                                       200, 'a request with no Origin gets an answer' );
};

subtest 'call refuses a version of the protocol that the server does not speak' => sub {
    is( post_json( $ping, 'MCP-Protocol-Version' => '1999-01-01' )->code,                         400, 'an unknown version gets 400' );
    is( post_json( $ping, 'MCP-Protocol-Version' => $Perldoc::MCP::PROTOCOL_VERSIONS[-1] )->code, 200, 'a version it speaks gets an answer' );
};

subtest 'call refuses a body longer than max_body' => sub {
    my $fits = $ping . ( q{ } x ( 64 - length $ping ) );
    $answers{$fits} = $answer;
    is( post_json($fits)->code,          200, 'a body of exactly max_body bytes gets an answer' );
    is( post_json( $fits . q{ } )->code, 413, 'one more byte gets 413' );
};

subtest 'read_body reads a body without a Content-Length up to the limit' => sub {
    my %read;
    foreach my $body (qw{abc abcd}) {
        open my $input, '<', \$body or die "Cannot read a string: $!";
        $read{$body} = Perldoc::MCP::PSGI::read_body( $input, 3 );
        close $input or die "Cannot close a string: $!";
    }
    is( $read{abc},  'abc', 'a body of max bytes is read whole' );
    is( $read{abcd}, undef, 'a longer body is refused' );
};

done_testing();
