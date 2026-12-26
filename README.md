# NAME

Perldoc::MCP - An MCP server that gives agents the POD of CPAN, a darkpan and core perl

# VERSION

version 0.001

# SYNOPSIS

```perl
use Perldoc::MCP;

# Serve the index over STDIN and STDOUT until the input ends.
Perldoc::MCP->new( index_path => '/path/to/index.sqlite' )->run();
```

# DESCRIPTION

An agent that writes Perl needs the API of the modules that it calls.  Without
this server it searches the web, or it guesses.  This server gives it the POD
of every distribution of a CPAN mirror, of a darkpan, and of the core
documentation of a perl, through two tools of the Model Context Protocol:

- `search_perldoc(query, limit?)`

    A full-text search, ranked by bm25.  A module that the query names ranks
    first, and so does a function of core that it names, such as `sprintf`.  Each
    hit is `Module::Name - section - snippet`.

- `get_pod(module, section?)`

    The POD of one module, rendered as text, or of one `=head1` or `=head2`
    section of it.  A long document is cut, and its sections are listed.

The server speaks JSON-RPC 2.0 over standard input and output, one message to
a line.  [Perldoc::MCP::PSGI](https://metacpan.org/pod/Perldoc%3A%3AMCP%3A%3APSGI) serves the same tools over HTTP.  Neither one writes to the index.  [Perldoc::Index::Ingest](https://metacpan.org/pod/Perldoc%3A%3AIndex%3A%3AIngest) fills the index, and
`bin/perldoc-index` runs it.

The server starts without an index.  Until one exists, each tool says so, and
says how to build one.

# METHODS

## call\_tool(params)

The result of tools/call.  A failure of the tool, such as a missing index, is a result with isError set, which the model reads, and not a JSON-RPC error.

- params

    HashRef - the params of the request: name and arguments

Returns HashRef, the result, or an error response for an unknown tool.

```perl
my $result = $server->call_tool( { name => 'get_pod', arguments => { module => 'Moo' } } );
```

## describe\_release(row)

Where a document came from, in a few words.

- row

    HashRef - with dist, version and source

Returns Str, such as "Moo 2.005005, cpan".

```perl
describe_release( { dist => 'Moo', version => '2.0', source => 'cpan' } ) eq 'Moo 2.0, cpan'
```

## error\_response(id, code, message)

A JSON-RPC error response.

- id

    Str|Int|Undef - the id of the request, undef if it is unknown

- code

    Int - the code of the error

- message

    Str - what went wrong

Returns HashRef, the response.

```perl
my $response = error_response( 1, -32_601, 'Method not found' );
```

## get\_pod(args)

The text that get\_pod returns.

- args

    HashRef - module, and section

Returns Str, the documentation.

Dies when the index does not have the module or the section.

```perl
my $text = $server->get_pod( { module => 'Moo', section => 'SYNOPSIS' } );
```

## handle\_line(line)

Answer one line of input: a JSON-RPC message, or a batch of them.

- line

    Str - the line, as bytes of UTF-8

Returns Str or Undef, the response as a line of JSON, or undef when there is nothing to answer, as for a notification.

```perl
my $response = $server->handle_line(qq({"jsonrpc":"2.0","id":1,"method":"ping"}));
```

## handle\_message(message)

Answer one JSON-RPC message.

- message

    Any - the decoded message

Returns HashRef or Undef, the response, or undef for a notification or a response.

```perl
my $response = $server->handle_message( { jsonrpc => '2.0', id => 1, method => 'ping' } );
```

## index

Open the index, read-only, the first time that a tool needs it.  A failure is not kept, so that an index built after the server started is found.

Returns a Perldoc::Index object, the index.

Dies when there is no index, or DBD::SQLite is missing; the message says how to make one.

```perl
my $index = $server->index();
```

## initialize(params)

The result of initialize.

- params

    HashRef - the params of the request

Returns HashRef, the result.

```perl
my $result = $server->initialize( { protocolVersion => '2025-06-18' } );
```

## list\_sections(chunks)

The headings of a document, as an indented list.

- chunks

    ArrayRef\[HashRef\] - the chunks of a document

Returns Str, one line for each heading.

```
print list_sections( $doc->{chunks} );
```

## new(index\_path)

Make a server.  The index is opened at the first call of a tool, not here, so that a server with no index still starts and answers.

- index\_path

    Str - the file of the index, by default Perldoc::Index->default\_path()

Returns a Perldoc::MCP object, the server.

```perl
my $server = Perldoc::MCP->new( index_path => $file );
```

## pick\_section(chunks, section)

The chunks of the first section that matches, and the chunks below it.  The section is a path of headings, such as "METHODS > new", or one heading, or the first word of one, as "sprintf" is of "sprintf FORMAT, LIST" in perlfunc. Case does not matter.

- chunks

    ArrayRef\[HashRef\] - the chunks of a document, in order

- section

    Str - the section to find

Returns a List object, the chunks, in order; none if no heading matches.

```perl
my @chunks = pick_section( $doc->{chunks}, 'SYNOPSIS' );
```

## run(in, out)

Serve the protocol over two handles, one message to a line, until the input ends.

- in

    FileHandle - where requests come from, by default STDIN

- out

    FileHandle - where responses go, by default STDOUT

Returns Int, 0.

```
Perldoc::MCP->new()->run( \*STDIN, \*STDOUT );
```

## search\_perldoc(args)

The text that search\_perldoc returns.

- args

    HashRef - query, and limit

Returns Str, one line for each hit.

Dies when there is no query, or no index.

```perl
my $text = $server->search_perldoc( { query => 'Moo has' } );
```

## server\_version

The version of this server, as a string.  The build declares it with package NAME VERSION, which makes $VERSION a version object, and JSON cannot encode an object.  A checkout has no version.

Returns Str, the version, or dev.

```perl
my $version = Perldoc::MCP::server_version();
```

## tool\_result(text, is\_error)

The result of a call of a tool.

- text

    Str - what the tool says

- is\_error

    Bool - whether the tool failed

Returns HashRef, the result.

```perl
my $result = tool_result( 'No index', 1 );
```

# SETUP

The perl on the `PATH` runs the server, so it needs the prerequisites of this
distribution.  In a checkout:

```
dzil listdeps --missing | cpanm
```

In Claude Code, the checkout is a plugin.  `.claude-plugin/plugin.json`
declares the server, so the checkout has no `.mcp.json`.  To load the plugin
for one session:

```
claude --plugin-dir /path/to/perldoc-mcp
```

To load it in every session, put the absolute path of the checkout in
`$CLAUDE_CODE_PLUGIN_DIRS`.  To check the manifest:

```
claude plugin validate /path/to/perldoc-mcp
```

Another client runs the server as a command:

```
# Codex, in ~/.codex/config.toml
[mcp_servers.perldoc]
command = "perl"
args = ["-I/path/to/perldoc-mcp/lib", "/path/to/perldoc-mcp/bin/perldoc-mcp"]
```

If a server on the network serves the index over HTTP, a client needs no
checkout and no index of its own.  [Perldoc::MCP::PSGI](https://metacpan.org/pod/Perldoc%3A%3AMCP%3A%3APSGI) is that server.  To
use it from Claude Code:

```perl
claude mcp add --scope user --transport http perldoc https://cpan.test.test/mcp
```

# THE INDEX

The file of the index is `$PERLDOC_MCP_INDEX`, or the default that
[Perldoc::Index](https://metacpan.org/pod/Perldoc%3A%3AIndex) names.  It holds only the newest release of each
distribution, as the mirror does.  A project that pins an older release may
find that its API differs.

# BUILDING THE INDEX

`bin/perldoc-index` builds the index, and brings it up to date.  It reads a
mirror of CPAN, such as one of [CPAN::Mini](https://metacpan.org/pod/CPAN%3A%3AMini), from a directory or over HTTP or
HTTPS.  It reads a darkpan in the same way.  With `--core`, it also reads the
documentation of the perl that runs it:

```
perl -Ilib bin/perldoc-index --source cpan=https://cpan.test.test/CPAN \
    --source darkpan=https://cpan.test.test/darkpan --core
```

Give the darkpan only when its `modules/02packages.details.txt.gz` exists.  A
source without that file fails.  The run still reads the other sources, but it
ends with exit status 1.

The first run reads every release, and it takes the longest.  For the whole of
CPAN, from a mirror on the local network, it took 34 minutes, and it wrote an
index of about 2.2 GB.  A later run reads only the releases that are new since
the last one.  When nothing is new, it takes a few seconds.

Run it after each sync of the mirror, for example from cron, an hour after the
sync starts:

```
41 4 * * * cd /path/to/perldoc-mcp && perl -Ilib bin/perldoc-index --quiet --source cpan=/path/to/mirror --core
```

## Where the index lives

The server reads the index from a local file, and it speaks only over
standard input and output.  So each machine that runs the server needs its own
copy of the index.  Build the index on that machine, or build it once and copy
the file to each machine.  Copy it only when no run of `bin/perldoc-index` is
in progress.  During a run, part of the index is in a second file, the
`-wal` file beside it.

The first search after the index has left the memory of the machine reads the
file from disk again.  On an index of all of CPAN, that search can take ten
seconds or more.  The next searches take less than a second.

## The status of a release

The index records the status of each release that it read.  A later run does
not read that release again.

- ok

    The documentation of the release is in the index.

- empty

    The release has no POD.

- partial

    The archive has an error after some of its files, and the documentation of
    those files is in the index.  Some old archives have data after the end of the
    archive, and [Archive::Tar](https://metacpan.org/pod/Archive%3A%3ATar) reports it as an error.

- unsupported

    The archive is not a tar file, for example a zip file.

- error

    No file of the archive could be read.

A release that the mirror does not have is not recorded, so the next run
tries it again.  [CPAN::Mini](https://metacpan.org/pod/CPAN%3A%3AMini) leaves out the releases of perl itself, and some
others, such as BioPerl.

# BUGS

Please report any bugs or feature requests on the bugtracker website
[https://github.com/Troglodyne-Internet-Widgets/perldoc-mcp/issues](https://github.com/Troglodyne-Internet-Widgets/perldoc-mcp/issues)

When submitting a bug or request, please include a test-file or a
patch to an existing test-file that illustrates the bug or desired
feature.

# AUTHORS

Current Maintainers:

- George S. Baugh <george@troglodyne.net>

# CONTRIBUTOR

Andy Baugh <andy@troglodyne.net>

# COPYRIGHT AND LICENSE

Copyright (c) 2026 Troglodyne LLC

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
