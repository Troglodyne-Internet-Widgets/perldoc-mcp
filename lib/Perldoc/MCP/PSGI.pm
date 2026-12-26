package Perldoc::MCP::PSGI;

# ABSTRACT: Serve Perldoc::MCP over HTTP, as a PSGI application

use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aas';

use List::Util qw{none};
use Readonly;

use Perldoc::MCP;

# The most bytes of a request body that the application reads.  A message to
# this server is usually a few hundred bytes.
Readonly our $MAX_BODY_BYTES => 1_048_576;

Readonly my $READ_BYTES => 65_536;

# Make the application.  The server opens the index at the first call of a
# tool, so a prefork server, such as Starman, opens it in each worker.
# @param   server      Perldoc::MCP  the server that answers, by default a new one
# @param   index_path  Str  the file of the index for the default server
# @param   origins     ArrayRef  the values of the Origin header that a browser may send, by default none
# @param   max_body    Int  the most bytes of a request body, by default $MAX_BODY_BYTES
# @returns Perldoc::MCP::PSGI  the application
# @example my $app = Perldoc::MCP::PSGI->new( index_path => $file )->to_app();
sub new {
    my ( $class, %args ) = @_;
    return bless {
        server   => $args{server} // Perldoc::MCP->new( index_path => $args{index_path} ),
        origins  => { map { $_ => 1 } @{ $args{origins} // [] } },
        max_body => $args{max_body} // $MAX_BODY_BYTES,
    }, $class;
}

# The application, as the code reference that PSGI calls.
# @returns CodeRef  the application
# @example my $app = Perldoc::MCP::PSGI->new()->to_app();
sub to_app {
    my ($self) = @_;
    return sub { return $self->call( $_[0] ) };
}

# Answer one HTTP request.  A POST carries one JSON-RPC message, or a batch,
# and gets the answer as JSON, with no stream and no session.
# @param   env  HashRef  the PSGI environment of the request
# @returns ArrayRef  the PSGI response
# @example my $response = $app->call($env);
sub call {
    my ( $self, $env ) = @_;

    # A browser sends Origin, and a page of another site must not reach a
    # server on this network through it.  Other clients send no Origin.
    my $origin  = $env->{HTTP_ORIGIN};
    my $allowed = $self->{origins};
    return plain_response( 403, 'Origin not allowed' ) if defined $origin && !$allowed->{$origin};

    return [ 405, [ Allow => 'POST', 'Content-Type' => 'text/plain' ], ['Only POST is served'] ]
      if $env->{REQUEST_METHOD} ne 'POST';

    my $version = $env->{HTTP_MCP_PROTOCOL_VERSION};
    return plain_response( 400, 'Unsupported MCP-Protocol-Version' )
      if defined $version && none { $_ eq $version } @Perldoc::MCP::PROTOCOL_VERSIONS;

    return plain_response( 413, 'Request body too large' ) if ( $env->{CONTENT_LENGTH} // 0 ) > $self->{max_body};
    my $body = read_body( $env->{'psgi.input'}, $self->{max_body} );
    return plain_response( 413, 'Request body too large' ) if !defined $body;

    my $response = $self->{server}->handle_line($body);
    return [ 202, [], [] ] if !defined $response;
    return [ 200, [ 'Content-Type' => 'application/json' ], [$response] ];
}

# Read a request body, up to a limit.
# @param   input  FileHandle  the input stream of the request
# @param   max    Int  the most bytes to read
# @returns Str|Undef  the body, or undef when it is longer than max
# @example my $body = read_body( $env->{'psgi.input'}, 1024 );
sub read_body {
    my ( $input, $max ) = @_;
    my $body = q{};
    while ( length $body <= $max ) {
        my $read = $input->read( $body, $READ_BYTES, length $body );
        last if !$read;
    }
    return length $body > $max ? undef : $body;
}

# A response of plain text.
# @param   status  Int  the HTTP status
# @param   text    Str  what went wrong
# @returns ArrayRef  the PSGI response
# @example my $response = plain_response( 403, 'Origin not allowed' );
sub plain_response {
    my ( $status, $text ) = @_;
    return [ $status, [ 'Content-Type' => 'text/plain' ], [$text] ];
}

1;

=head1 SYNOPSIS

    # perldoc-mcp.psgi
    use Perldoc::MCP::PSGI;
    Perldoc::MCP::PSGI->new( index_path => '/path/to/index.sqlite' )->to_app();

=head1 DESCRIPTION

This application serves the tools of L<Perldoc::MCP> to clients on other
machines, through the Streamable HTTP transport of the Model Context Protocol.
One server then holds the index for all of them, so a client needs no index of
its own.

A server such as Starman runs the F<.psgi> file of the SYNOPSIS.  Then a
client is pointed at the URL that the web server gives it:

    starman --listen /path/to/perldoc-mcp.sock perldoc-mcp.psgi
    claude mcp add --scope user --transport http perldoc https://cpan.test.test/mcp

A client sends a JSON-RPC message in a POST, and the answer comes back as
C<application/json>.  A message that needs no answer, such as a notification,
gets C<202 Accepted>.  The application opens no event stream and keeps no
session, so every other method gets C<405 Method Not Allowed>.

The application refuses these requests:

=over

=item C<403>

A request with an C<Origin> header that C<origins> does not list.  A browser
sends that header, and other clients do not.

=item C<400>

A request with an C<MCP-Protocol-Version> header that L<Perldoc::MCP> does not
speak.

=item C<413>

A request body longer than C<max_body> bytes.

=back

The application asks for no authentication.  The documentation in the index
is public, and every tool only reads.

=cut
