package Perldoc::MCP;

# ABSTRACT: An MCP server that gives agents the POD of CPAN, a darkpan and core perl

use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aas';

use Cpanel::JSON::XS ();
use List::Util       qw{none};
use Readonly;

# The versions of the protocol that this server speaks, newest first.  A
# client that asks for another one gets the newest.
Readonly our @PROTOCOL_VERSIONS => qw{2025-11-25 2025-06-18 2025-03-26 2024-11-05};

# The most characters that get_pod returns.  A longer document is cut, and the
# list of its sections follows, so that the caller can ask for one.
our $MAX_POD_CHARS = 24_000;

Readonly my $PARSE_ERROR      => -32_700;
Readonly my $INVALID_REQUEST  => -32_600;
Readonly my $METHOD_NOT_FOUND => -32_601;
Readonly my $INVALID_PARAMS   => -32_602;

Readonly my $INSTRUCTIONS => <<'TEXT';
This server holds the POD of every distribution on CPAN (the newest release of each), of a private darkpan, and of core perl (perlfunc, perlop, perlvar, perlre and the rest).
For a question about a Perl module or a Perl builtin, use these tools before a web search or your memory of the API.
If you know the module, call get_pod with its name.  Otherwise call search_perldoc.
TEXT

Readonly my @TOOLS => (
    {
        name        => 'search_perldoc',
        title       => 'Search Perl documentation',
        description => 'Full-text search of the POD of CPAN modules, our darkpan and core perl (perlfunc, perlop, perlvar, ...). '
          . 'Use this instead of web search for Perl/CPAN module documentation, when you do not know which module documents a thing. '
          . 'Each hit is "Module::Name - section - snippet". A query that names a module ranks that module first. '
          . 'Then call get_pod for the full text.',
        inputSchema => {
            type       => 'object',
            properties => {
                query => { type => 'string',  description => 'Words to find, such as "parse JSON stream" or "Moo has isa"' },
                limit => { type => 'integer', description => 'The most hits to return (default 10, at most 50)', minimum => 1, maximum => 50 },
            },
            required => ['query'],
        },
        annotations => { readOnlyHint => Cpanel::JSON::XS::true, openWorldHint => Cpanel::JSON::XS::false },
    },
    {
        name        => 'get_pod',
        title       => 'Read the POD of a Perl module',
        description => 'The documentation of one Perl module or core page, rendered as text: the POD of the newest release on CPAN, '
          . 'of our darkpan, or of core perl. '
          . 'Use this instead of web search for Perl/CPAN module documentation, for the exact API of a module you know. '
          . 'Give section to read one =head1 or =head2 section, such as "SYNOPSIS" or "new"; a long document is cut and lists its sections. '
          . 'Core pages are modules too: perlfunc, perlop, perlvar, perlre, perlsyn.',
        inputSchema => {
            type       => 'object',
            properties => {
                module  => { type => 'string', description => 'The module, such as "List::Util", or a core page, such as "perlfunc"' },
                section => { type => 'string', description => 'A heading of the document, such as "SYNOPSIS" or "METHODS > new"' },
            },
            required => ['module'],
        },
        annotations => { readOnlyHint => Cpanel::JSON::XS::true, openWorldHint => Cpanel::JSON::XS::false },
    },
);

# Make a server.  The index is opened at the first call of a tool, not here,
# so that a server with no index still starts and answers.
# @param   index_path  Str  the file of the index, by default Perldoc::Index->default_path()
# @returns Perldoc::MCP  the server
# @example my $server = Perldoc::MCP->new( index_path => $file );
sub new {
    my ( $class, %args ) = @_;
    return bless {
        index_path => $args{index_path},
        json       => Cpanel::JSON::XS->new()->utf8()->canonical(),
    }, $class;
}

# Serve the protocol over two handles, one message to a line, until the input
# ends.
# @param   in   FileHandle  where requests come from, by default STDIN
# @param   out  FileHandle  where responses go, by default STDOUT
# @returns Int  0
# @example Perldoc::MCP->new()->run( \*STDIN, \*STDOUT );
sub run {
    my ( $self, $in, $out ) = @_;
    $in  //= \*STDIN;
    $out //= \*STDOUT;
    $out->autoflush(1);
    while ( my $line = <$in> ) {
        next if $line !~ m/\S/x;
        my $response = $self->handle_line($line);
        print {$out} $response, "\n" if defined $response;
    }
    return 0;
}

# Answer one line of input: a JSON-RPC message, or a batch of them.
# @param   line  Str  the line, as bytes of UTF-8
# @returns Str|Undef  the response as a line of JSON, or undef when there is
#   nothing to answer, as for a notification
# @example my $response = $server->handle_line(qq({"jsonrpc":"2.0","id":1,"method":"ping"}));
sub handle_line {
    my ( $self, $line ) = @_;
    my $message = eval { $self->{json}->decode($line) };
    return $self->{json}->encode( error_response( undef, $PARSE_ERROR, 'Parse error' ) ) if !defined $message;

    if ( ref $message eq 'ARRAY' ) {
        return $self->{json}->encode( error_response( undef, $INVALID_REQUEST, 'Empty batch' ) ) if !@{$message};
        my @responses;
        foreach my $one ( @{$message} ) {
            my $response = $self->handle_message($one);
            push @responses, $response if defined $response;
        }
        return @responses ? $self->{json}->encode( \@responses ) : undef;
    }
    my $response = $self->handle_message($message);
    return defined $response ? $self->{json}->encode($response) : undef;
}

# Answer one JSON-RPC message.
# @param   message  Any  the decoded message
# @returns HashRef|Undef  the response, or undef for a notification or a response
# @example my $response = $server->handle_message( { jsonrpc => '2.0', id => 1, method => 'ping' } );
sub handle_message {
    my ( $self, $message ) = @_;
    return error_response( undef, $INVALID_REQUEST, 'Invalid request' ) if ref $message ne 'HASH';

    my $id     = $message->{id};
    my $method = $message->{method};

    # A response from the client, to a request that this server never sends,
    # and a notification, such as notifications/initialized, get no answer.
    return                                                            if !defined $method || !exists $message->{id};
    return error_response( $id, $INVALID_REQUEST, 'Invalid request' ) if ref $method;

    my $params   = ref $message->{params} eq 'HASH' ? $message->{params} : {};
    my %handlers = (
        'initialize' => sub { return $self->initialize($params) },
        'ping'       => sub { return {} },
        'tools/list' => sub { return { tools => [@TOOLS] } },
        'tools/call' => sub { return $self->call_tool($params) },
    );
    my $handler = $handlers{$method} // return error_response( $id, $METHOD_NOT_FOUND, "Method not found: $method" );
    my $result  = $handler->();
    return error_response( $id, @{ $result->{error} }{qw{code message}} ) if exists $result->{error};
    return { jsonrpc => '2.0', id => $id, result => $result };
}

# The result of initialize.
# @param   params  HashRef  the params of the request
# @returns HashRef  the result
# @example my $result = $server->initialize( { protocolVersion => '2025-06-18' } );
sub initialize {
    my ( $self, $params ) = @_;
    my $asked   = $params->{protocolVersion} // q{};
    my $version = ( grep { $_ eq $asked } @PROTOCOL_VERSIONS ) ? $asked : $PROTOCOL_VERSIONS[0];
    return {
        protocolVersion => $version,
        capabilities    => { tools => { listChanged => Cpanel::JSON::XS::false } },
        serverInfo      => { name  => 'perldoc-mcp', version => server_version() },
        instructions    => $INSTRUCTIONS,
    };
}

# The version of this server, as a string.  The build declares it with
# package NAME VERSION, which makes $VERSION a version object, and JSON cannot
# encode an object.  A checkout has no version.
# @returns Str  the version, or dev
# @example my $version = Perldoc::MCP::server_version();
sub server_version {
    return defined $Perldoc::MCP::VERSION ? "$Perldoc::MCP::VERSION" : 'dev';
}

# The result of tools/call.  A failure of the tool, such as a missing index,
# is a result with isError set, which the model reads, and not a JSON-RPC
# error.
# @param   params  HashRef  the params of the request: name and arguments
# @returns HashRef  the result, or an error response for an unknown tool
# @example my $result = $server->call_tool( { name => 'get_pod', arguments => { module => 'Moo' } } );
sub call_tool {
    my ( $self, $params ) = @_;
    my $name  = $params->{name} // q{};
    my $args  = ref $params->{arguments} eq 'HASH' ? $params->{arguments} : {};
    my %tools = (
        search_perldoc => sub { return $self->search_perldoc($args) },
        get_pod        => sub { return $self->get_pod($args) },
    );
    my $tool = $tools{$name} // return error_response( undef, $INVALID_PARAMS, "Unknown tool: $name" );

    my $text = eval { $tool->() };
    return tool_result( $text, 0 ) if defined $text;
    my $error = $@ || "The tool returned nothing\n";
    return tool_result( $error, 1 );
}

# Open the index, read-only, the first time that a tool needs it.  A failure is
# not kept, so that an index built after the server started is found.
# @returns Perldoc::Index  the index
# @throws  when there is no index, or DBD::SQLite is missing; the message says
#   how to make one
# @example my $index = $server->index();
sub index {    ## no critic (Subroutines::ProhibitBuiltinHomonyms)
    my ($self) = @_;
    return $self->{index} if $self->{index};
    my $index = eval {
        require Perldoc::Index;
        Perldoc::Index->new( path => $self->{index_path}, readonly => 1 );
    };
    if ( !$index ) {
        my $error = $@;
        die "The perldoc index is not available: $error" . "Build one with: perl -Ilib bin/perldoc-index --source cpan=/path/to/mirror --core\n" . "and name it with \$PERLDOC_MCP_INDEX if it is not at the default path.  Until then, use another source of documentation.\n";
    }
    return $self->{index} = $index;
}

# The text that search_perldoc returns.
# @param   args  HashRef  query, and limit
# @returns Str  one line for each hit
# @throws  when there is no query, or no index
# @example my $text = $server->search_perldoc( { query => 'Moo has' } );
sub search_perldoc {
    my ( $self, $args ) = @_;
    my $query = $args->{query};
    die "search_perldoc needs a query\n" if !defined $query || ref $query || $query !~ m/\w/x;
    my $limit = $args->{limit} // 10;
    $limit = 10 if ref $limit || $limit !~ m/\A\d+\z/x || $limit < 1;
    $limit = 50 if $limit > 50;

    my $hits = $self->index()->search( $query, $limit );
    return "No documentation matches \"$query\".\n" if !@{$hits};
    my $text = q{};
    foreach my $hit ( @{$hits} ) {
        my $snippet = $hit->{snippet} =~ s/\s+/ /gxr;
        my $section = $hit->{section} eq q{} ? q{} : " - $hit->{section}";
        $text .= "$hit->{module}$section - $snippet (" . describe_release($hit) . ")\n";
    }
    return $text;
}

# The text that get_pod returns.
# @param   args  HashRef  module, and section
# @returns Str  the documentation
# @throws  when the index does not have the module or the section
# @example my $text = $server->get_pod( { module => 'Moo', section => 'SYNOPSIS' } );
sub get_pod {
    my ( $self,   $args )    = @_;
    my ( $module, $section ) = @{$args}{qw{module section}};
    die "get_pod needs a module\n" if !defined $module || ref $module || $module !~ m/\S/x;
    $module =~ s/\A\s+|\s+\z//gx;

    my $doc    = $self->index()->get_doc($module) // die "No documentation for $module.  Check the spelling, or call search_perldoc to find the module.\n";
    my @chunks = @{ $doc->{chunks} };
    my $head   = "$doc->{module}" . ( defined $doc->{abstract} ? " - $doc->{abstract}" : q{} ) . ' (' . describe_release($doc) . ")\n\n";

    if ( defined $section && !ref $section && $section =~ m/\S/x ) {
        my @picked = pick_section( \@chunks, $section );
        die "$doc->{module} has no section \"$section\".  Its sections are:\n" . list_sections( \@chunks ) if !@picked;
        @chunks = @picked;
    }

    my $text = $head . join q{}, map { $_->{body} } @chunks;
    return $text if length $text <= $MAX_POD_CHARS;
    return substr( $text, 0, $MAX_POD_CHARS ) . "\n\n[Cut at $MAX_POD_CHARS characters.  Call get_pod with a section to read one.  The sections are:]\n" . list_sections( $doc->{chunks} );
}

# The chunks of the first section that matches, and the chunks below it.  The
# section is a path of headings, such as "METHODS > new", or one heading, or
# the first word of one, as "sprintf" is of "sprintf FORMAT, LIST" in perlfunc.
# Case does not matter.
# @param   chunks   ArrayRef[HashRef]  the chunks of a document, in order
# @param   section  Str  the section to find
# @returns List  the chunks, in order; none if no heading matches
# @example my @chunks = pick_section( $doc->{chunks}, 'SYNOPSIS' );
sub pick_section {
    my ( $chunks, $section ) = @_;
    my $want = lc( $section =~ s/\A\s+|\s+\z//gxr );
    my @picked;
    my $level;
    foreach my $chunk ( @{$chunks} ) {
        if ( defined $level ) {
            last if $chunk->{level} <= $level;
            push @picked, $chunk;
            next;
        }
        my ($first_word) = $chunk->{heading} =~ m/\A ([^\s(]+)/x;
        next if none { defined && lc eq $want } $chunk->{section}, $chunk->{heading}, $first_word;
        $level = $chunk->{level};
        push @picked, $chunk;
    }
    return @picked;
}

# The headings of a document, as an indented list.
# @param   chunks  ArrayRef[HashRef]  the chunks of a document
# @returns Str  one line for each heading
# @example print list_sections( $doc->{chunks} );
sub list_sections {
    my ($chunks) = @_;
    return join q{}, map { ( q{  } x $_->{level} ) . "$_->{heading}\n" } grep { $_->{heading} ne q{} } @{$chunks};
}

# Where a document came from, in a few words.
# @param   row  HashRef  with dist, version and source
# @returns Str  such as "Moo 2.005005, cpan"
# @example describe_release( { dist => 'Moo', version => '2.0', source => 'cpan' } ) eq 'Moo 2.0, cpan'
sub describe_release {
    my ($row)   = @_;
    my $release = join q{ }, grep { defined && $_ ne q{} } @{$row}{qw{dist version}};
    return join q{, }, grep { $_ ne q{} } $release, $row->{source} // q{};
}

# The result of a call of a tool.
# @param   text      Str   what the tool says
# @param   is_error  Bool  whether the tool failed
# @returns HashRef  the result
# @example my $result = tool_result( 'No index', 1 );
sub tool_result {
    my ( $text, $is_error ) = @_;
    return {
        content => [ { type => 'text', text => $text } ],
        isError => $is_error ? Cpanel::JSON::XS::true : Cpanel::JSON::XS::false,
    };
}

# A JSON-RPC error response.
# @param   id       Str|Int|Undef  the id of the request, undef if it is unknown
# @param   code     Int  the code of the error
# @param   message  Str  what went wrong
# @returns HashRef  the response
# @example my $response = error_response( 1, -32_601, 'Method not found' );
sub error_response {
    my ( $id, $code, $message ) = @_;
    return { jsonrpc => '2.0', id => $id, error => { code => $code, message => $message } };
}

1;

=head1 SYNOPSIS

    use Perldoc::MCP;

    # Serve the index over STDIN and STDOUT until the input ends.
    Perldoc::MCP->new( index_path => '/path/to/index.sqlite' )->run();

=head1 SETUP

The perl on the C<PATH> runs the server, so it needs the prerequisites of this
distribution.  In a checkout:

    dzil listdeps --missing | cpanm

In Claude Code, the checkout is a plugin.  F<.claude-plugin/plugin.json>
declares the server, so the checkout has no F<.mcp.json>.  To load the plugin
for one session:

    claude --plugin-dir /path/to/perldoc-mcp

To load it in every session, put the absolute path of the checkout in
C<$CLAUDE_CODE_PLUGIN_DIRS>.  To check the manifest:

    claude plugin validate /path/to/perldoc-mcp

Another client runs the server as a command:

    # Codex, in ~/.codex/config.toml
    [mcp_servers.perldoc]
    command = "perl"
    args = ["-I/path/to/perldoc-mcp/lib", "/path/to/perldoc-mcp/bin/perldoc-mcp"]

If a server on the network serves the index over HTTP, a client needs no
checkout and no index of its own.  L<Perldoc::MCP::PSGI> is that server.  To
use it from Claude Code:

    claude mcp add --scope user --transport http perldoc https://cpan.test.test/mcp

=head1 DESCRIPTION

An agent that writes Perl needs the API of the modules that it calls.  Without
this server it searches the web, or it guesses.  This server gives it the POD
of every distribution of a CPAN mirror, of a darkpan, and of the core
documentation of a perl, through two tools of the Model Context Protocol:

=over

=item C<search_perldoc(query, limit?)>

A full-text search, ranked by bm25.  A module that the query names ranks
first, and so does a function of core that it names, such as C<sprintf>.  Each
hit is C<Module::Name - section - snippet>.

=item C<get_pod(module, section?)>

The POD of one module, rendered as text, or of one C<=head1> or C<=head2>
section of it.  A long document is cut, and its sections are listed.

=back

The server speaks JSON-RPC 2.0 over standard input and output, one message to
a line.  L<Perldoc::MCP::PSGI> serves the same tools over HTTP.  Neither one writes to the index.  L<Perldoc::Index::Ingest> fills the index, and
F<bin/perldoc-index> runs it.

The server starts without an index.  Until one exists, each tool says so, and
says how to build one.

=head1 THE INDEX

The file of the index is C<$PERLDOC_MCP_INDEX>, or the default that
L<Perldoc::Index> names.  It holds only the newest release of each
distribution, as the mirror does.  A project that pins an older release may
find that its API differs.

=head1 BUILDING THE INDEX

F<bin/perldoc-index> builds the index, and brings it up to date.  It reads a
mirror of CPAN, such as one of L<CPAN::Mini>, from a directory or over HTTP or
HTTPS.  It reads a darkpan in the same way.  With C<--core>, it also reads the
documentation of the perl that runs it:

    perl -Ilib bin/perldoc-index --source cpan=https://cpan.test.test/CPAN \
        --source darkpan=https://cpan.test.test/darkpan --core

Give the darkpan only when its F<modules/02packages.details.txt.gz> exists.  A
source without that file fails.  The run still reads the other sources, but it
ends with exit status 1.

The first run reads every release, and it takes the longest.  For the whole of
CPAN, from a mirror on the local network, it took 34 minutes, and it wrote an
index of about 2.2 GB.  A later run reads only the releases that are new since
the last one.  When nothing is new, it takes a few seconds.

Run it after each sync of the mirror, for example from cron, an hour after the
sync starts:

    41 4 * * * cd /path/to/perldoc-mcp && perl -Ilib bin/perldoc-index --quiet --source cpan=/path/to/mirror --core

=head2 Where the index lives

The server reads the index from a local file, and it speaks only over
standard input and output.  So each machine that runs the server needs its own
copy of the index.  Build the index on that machine, or build it once and copy
the file to each machine.  Copy it only when no run of F<bin/perldoc-index> is
in progress.  During a run, part of the index is in a second file, the
F<-wal> file beside it.

The first search after the index has left the memory of the machine reads the
file from disk again.  On an index of all of CPAN, that search can take ten
seconds or more.  The next searches take less than a second.

=head2 The status of a release

The index records the status of each release that it read.  A later run does
not read that release again.

=over

=item ok

The documentation of the release is in the index.

=item empty

The release has no POD.

=item partial

The archive has an error after some of its files, and the documentation of
those files is in the index.  Some old archives have data after the end of the
archive, and L<Archive::Tar> reports it as an error.

=item unsupported

The archive is not a tar file, for example a zip file.

=item error

No file of the archive could be read.

=back

A release that the mirror does not have is not recorded, so the next run
tries it again.  L<CPAN::Mini> leaves out the releases of perl itself, and some
others, such as BioPerl.

=cut
