#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aas';

use Test2::V1 -i;
use Test2::Plugin::NoWarnings;
use Test2::Plugin::UTF8;
use FindBin::libs;
use Encode qw{encode};

use Perldoc::Index::Chunker qw{extract_pod chunk_pod module_name plain_heading to_chars};

subtest 'extract_pod' => sub {
    my $source = "package Foo;\nmy \$x = 1;\n\n=head1 NAME\n\nFoo - a\n\n=cut\n\nsub bar { '=head1 not POD' }\n\n=head2 later\n\nText.\n";
    my $pod    = extract_pod($source);
    like( $pod, qr/^=head1 [ ] NAME$/mx,  'POD before a =cut is kept' );
    like( $pod, qr/^=head2 [ ] later$/mx, 'POD after the code is kept, to the end of the file' );
    unlike( $pod, qr/package|sub \s bar|=cut/x, 'neither the code nor the =cut is kept' );
    is( extract_pod("package Foo;\n1;\n"), q{}, 'a file with no POD has none' );
};

subtest 'plain_heading' => sub {
    is( plain_heading('C<< $obj->new(%args) >>'),       '$obj->new(%args)',           'the long form of a code keeps a > inside it' );
    is( plain_heading('B<bold I<and italic>>'),         'bold and italic',            'nested codes are stripped' );
    is( plain_heading('L<the text|Some::Module>'),      'the text',                   'a link with text shows the text' );
    is( plain_heading('L<Some::Module/"A section">'),   'A section in Some::Module',  'a link to a section names both' );
    is( plain_heading('L</local>'),                     'local',                      'a link inside the page shows the section' );
    is( plain_heading('L<https://cpan.test.test/x/y>'), 'https://cpan.test.test/x/y', 'a URL is not split at its slashes' );
    is( plain_heading("X<index entry>new  \n"),         'new',                        'an index entry shows nothing, and space is trimmed' );
    is( plain_heading('see L<> and L</>'),              'see and',                    'an empty link shows nothing' );
};

subtest 'to_chars' => sub {
    my $cafe   = "caf\N{LATIN SMALL LETTER E WITH ACUTE}";
    my $utf8   = encode( 'UTF-8',      $cafe );
    my $latin1 = encode( 'ISO-8859-1', $cafe );
    my $smile  = "smile \N{WHITE SMILING FACE}";
    is( to_chars( $utf8,   undef ),        $cafe,  'bytes that are UTF-8 decode as UTF-8' );
    is( to_chars( $latin1, undef ),        $cafe,  'bytes that are not UTF-8 decode as Latin-1' );
    is( to_chars( $latin1, 'iso-8859-1' ), $cafe,  'a declared encoding decides' );
    is( to_chars( $smile,  'latin1' ),     $smile, 'characters are left alone, whatever the declared encoding' );
};

subtest 'chunk_pod' => sub {
    my $pod = <<"POD";
=encoding utf8

Before any heading.

=head1 NAME

Foo - caf\xc3\xa9

=head1 METHODS

=head2 C<new(%args)>

Makes one.

=head3 Deeper

Still in new.

=head1 SEE ALSO

L<Bar>
POD
    my $chunks = chunk_pod($pod);
    is(
        [ map { [ @{$_}{qw{level heading section}} ] } @{$chunks} ],
        [ [ 0, q{}, q{} ], [ 1, 'NAME', 'NAME' ], [ 1, 'METHODS', 'METHODS' ], [ 2, 'new(%args)', 'METHODS > new(%args)' ], [ 1, 'SEE ALSO', 'SEE ALSO' ] ],
        'a chunk for the text before the headings, and for each head1 and head2, with the path of its headings',
    );
    like( $chunks->[1]{text}, qr/Foo \s - \s caf\x{e9}/x,         'the text is rendered, and decoded by the =encoding of the file' );
    like( $chunks->[3]{text}, qr/Deeper .* Still \s in \s new/sx, 'a head3 stays in the chunk of its head2' );
    is( chunk_pod(q{}), [], 'no POD makes no chunks' );
};

subtest 'chunk_pod splits a long list at its items' => sub {
    my $filler = "Filler text that makes the section long.\n\n" x 200;
    my $pod    = <<"POD";
=head2 Functions

The list follows.

=over 4

=item open FILEHANDLE,EXPR

=item open FILEHANDLE

Opens a file.

=over 4

=item nested

Inside open.

=back

=item C<close>

Closes it. $filler

=back

After the list.
POD
    my $chunks = chunk_pod($pod);
    is(
        [ map { [ @{$_}{qw{level heading section}} ] } @{$chunks} ],
        [ [ 2, 'Functions', 'Functions' ], [ 3, 'open FILEHANDLE,EXPR', 'Functions > open FILEHANDLE,EXPR' ], [ 3, 'close', 'Functions > close' ] ],
        'an entry for each item, and consecutive items make one entry'
    );
    like( $chunks->[0]{text}, qr/The \s list \s follows .* After \s the \s list/sx, 'the text outside the list stays with the heading' );
    unlike( $chunks->[0]{text}, qr/Opens/x, 'the items leave the chunk of the heading' );
    like( $chunks->[1]{text}, qr/open \s FILEHANDLE \n .* Opens \s a \s file .* nested .* Inside \s open/sx, 'an entry keeps its other forms and its nested list' );

    local $Perldoc::Index::Chunker::SPLIT_ITEMS_OVER = 1_000_000;
    is( scalar @{ chunk_pod($pod) }, 1, 'a section under the threshold is not split' );
};

subtest 'module_name' => sub {
    my $pod = "=head1 NAME\nX<entry>\n\nThe::Named - What it does\n\n=cut\n";
    is( [ module_name( 'lib/Foo/Bar.pm', "package Other;\n",                 $pod ) ],                     [ 'Foo::Bar',   'What it does' ], 'under lib/ the path names the module' );
    is( [ module_name( 'Bar.pm',         "use strict;\npackage Foo::Bar;\n", $pod ) ],                     [ 'Foo::Bar',   'What it does' ], 'elsewhere the package line names it' );
    is( [ module_name( 'docs/Thing.pod', q{},                                $pod ) ],                     [ 'The::Named', 'What it does' ], 'a .pod outside lib/ takes its NAME' );
    is( [ module_name( 'bin/foo-bar',    q{},                                "=head1 SYNOPSIS\n\nx\n" ) ], [ 'foo-bar',    undef ],          'with no NAME, the file names it' );
};

done_testing;
