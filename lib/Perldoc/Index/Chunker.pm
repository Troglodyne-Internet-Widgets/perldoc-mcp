package Perldoc::Index::Chunker;

# ABSTRACT: Split the POD of one file into sections, rendered as text

use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aas';

use Encode         qw{decode find_encoding};
use Exporter       qw{import};
use File::Basename qw{basename};
use Pod::Text      ();

our @EXPORT_OK = qw{extract_pod chunk_pod module_name plain_heading render_text to_chars};

# The width that Pod::Text wraps at.  A reader of the text is a model, which
# does not need short lines, so this only keeps a paragraph from being one line.
our $WIDTH = 100;

# A section of more bytes of POD than this is split at the C<=item> entries of its
# list, as perlfunc and perlvar need: each function and variable of those is an
# C<=item>, and a whole section of them is too long to read for one.
our $SPLIT_ITEMS_OVER = 6000;

# The C<=encoding> that a piece of POD declares.
# @param   pod  Str  the POD
# @returns Str|Undef  the name of the encoding, or undef if it declares none
# @example my $encoding = pod_encoding($pod);
sub pod_encoding {
    my ($pod)      = @_;
    my ($encoding) = $pod =~ m/^=encoding [ \t]+ (\S+)/mx;
    return $encoding;
}

# Decode bytes of POD into characters.
# The C<=encoding> of the file decides, when perl knows it.  Without one, the
# bytes are UTF-8 if they decode as UTF-8, and Latin-1 if they do not, which
# is the guess that Pod::Simple makes too.
# @param   bytes     Str  the bytes
# @param   encoding  Str  the C<=encoding> of the file, if any
# @returns Str  the characters
# @example my $text = to_chars( $bytes, 'utf8' );
sub to_chars {
    my ( $bytes, $encoding ) = @_;
    return $bytes if utf8::is_utf8($bytes);
    my $declared = defined $encoding ? find_encoding($encoding) : undef;
    return $declared->decode( $bytes, Encode::FB_DEFAULT ) if $declared;
    my $copy  = $bytes;
    my $chars = eval { decode( 'UTF-8', $copy, Encode::FB_CROAK ) };
    return $chars // decode( 'ISO-8859-1', $bytes );
}

# The POD of a Perl file, without the code around it.
# A line that starts with = and a letter starts POD, and C<=cut> ends it, as perl
# itself reads them.
# @param   source  Str  the text of the file
# @returns Str  the POD, or the empty string if the file has none
# @example my $pod = extract_pod($text);
sub extract_pod {
    my ($source) = @_;
    my $pod      = q{};
    my $in       = 0;
    while ( $source =~ m/\G ( [^\n]* (?:\n|\z) )/gcx ) {
        my $line = $1;
        last if $line eq q{};
        if ( $line =~ m/\A = ([[:alpha:]] \S*)/x ) {
            if ( $1 eq 'cut' ) {
                $in = 0;
                $pod .= "\n";
                next;
            }
            $in = 1;
        }
        $pod .= $line if $in;
    }
    return $pod;
}

# Strip the formatting codes from a line of POD, such as the text of a heading.
# A link keeps its text, or else its target.
# @param   text  Str  one line of POD
# @returns Str  the text with no formatting codes
# @example plain_heading('C<new(%args)>') eq 'new(%args)'
sub plain_heading {
    my ($text) = @_;

    # The long form, C<< $x->y >>, first, because a > inside it would end the
    # short form early.
    1 while $text =~ s/ ([[:upper:]]) <{2,} \s+ (.*?) \s+ >{2,} /code_text($2, $1)/ex;
    1 while $text =~ s/ ([[:upper:]]) < ([^<>]*) > /code_text($2, $1)/ex;
    $text =~ s/\s+/ /gx;
    $text =~ s/\A\s|\s\z//gx;
    return $text;
}

# The text that one formatting code shows.
# @param   inner  Str  what is between the angle brackets
# @param   code   Str  the letter of the code, if known
# @returns Str  the text to show
# @example code_text('text|Foo::Bar', 'L') eq 'text'
sub code_text {
    my ( $inner, $code ) = @_;
    $code //= q{};
    return q{}    if $code eq 'X' || $code eq 'Z';
    return $inner if $code ne 'L';
    my $bar = index $inner, q{|};
    return substr( $inner, 0, $bar ) if $bar >= 0;
    return $inner                    if index( $inner, '://' ) >= 0;

    my ( $page, $section ) = split m{/}x, $inner, 2;
    $page    //= q{};
    $section //= q{};
    $section =~ s/\A "|" \z//gx;
    return $page    if $section eq q{};
    return $section if $page eq q{};
    return "$section in $page";
}

# Render a piece of POD as plain text.
# @param   pod       Str  the POD, which need not start with C<=pod>
# @param   encoding  Str  the C<=encoding> of the file it came from, if any
# @returns Str  the text, in characters
# @example my $text = render_text("=head1 NAME\n\nFoo - bar\n");
sub render_text {
    my ( $pod, $encoding ) = @_;
    my $parser = Pod::Text->new( width => $WIDTH, indent => 2, sentence => 0, errors => 'none', encoding => 'UTF-8' );
    my $out    = q{};
    $parser->output_string( \$out );
    my $head = defined $encoding ? "=encoding $encoding\n\n" : "=pod\n\n";
    $parser->parse_string_document( $head . $pod . "\n\n=cut\n" );
    return decode( 'UTF-8', $out );
}

# Split POD at each C<=head1> and C<=head2> into chunks, each rendered as text.
# A C<=head3> or deeper stays inside the chunk of the heading above it.  Text
# before the first heading is a chunk whose section is the empty string.
# @param   pod  Str  the POD of one file
# @returns ArrayRef[HashRef]  each with level, heading, section and text; section
#   is the path of headings, such as "METHODS > new"
# @example my $chunks = chunk_pod($pod);
sub chunk_pod {
    my ($pod) = @_;
    my $encoding = pod_encoding($pod);

    my @pieces;
    my $current = { level => 0, heading => q{}, pod => q{} };
    while ( $pod =~ m/\G ( [^\n]* (?:\n|\z) )/gcx ) {
        my $line = $1;
        last if $line eq q{};
        if ( $line =~ m/\A =head([12]) \s+ (.*?) \s* \z/sx ) {
            push @pieces, $current;
            $current = { level => $1, heading => to_chars( plain_heading($2), $encoding ), pod => $line };
            next;
        }
        next if $line =~ m/\A =(?:encoding|pod|cut) \b/x;
        $current->{pod} .= $line;
    }
    push @pieces, $current;

    my @chunks;
    my $head1 = q{};
    foreach my $piece (@pieces) {
        next if $piece->{pod} !~ m/\S/x;
        $head1 = $piece->{heading} if $piece->{level} == 1;
        my $section = $piece->{level} == 2 && $head1 ne q{} ? "$head1 > $piece->{heading}" : $piece->{heading};

        my ( $own, $items ) = length $piece->{pod} > $SPLIT_ITEMS_OVER ? split_items( $piece->{pod} ) : ( $piece->{pod}, [] );
        my $text = render_text( $own, $encoding );
        push @chunks, { level => $piece->{level}, heading => $piece->{heading}, section => $section, text => $text }
          if $text =~ m/\S/x;
        foreach my $item ( @{$items} ) {
            my $heading = to_chars( $item->{heading}, $encoding );
            push @chunks, {
                level   => $piece->{level} + 1,
                heading => $heading,
                section => $section eq q{} ? $heading : "$section > $heading",
                text    => render_text( "=over 4\n\n$item->{pod}\n=back\n", $encoding ),
            };
        }
    }
    return \@chunks;
}

# Split a section at the C<=item> entries of its outermost list.  Consecutive
# C<=item> lines, as perlfunc writes for each form of one function, start one
# entry.  A nested list stays inside its entry.
# @param   pod  Str  the POD of one section
# @returns List  the POD before the first entry, and an ArrayRef of entries, each
#   with heading and pod; no entries if the section has no list
# @example my ( $intro, $items ) = split_items($pod);
sub split_items {
    my ($pod) = @_;
    my ( $own, @items ) = (q{});
    my $depth      = 0;
    my $only_items = 0;
    while ( $pod =~ m/\G ( [^\n]* (?:\n|\z) )/gcx ) {
        my $line = $1;
        last if $line eq q{};

        # The =over and =back of the outermost list go: chunk_pod wraps each
        # entry in a list of its own.
        if ( $line =~ m/\A =over \b/x ) {
            next if ++$depth == 1;
        }
        elsif ( $line =~ m/\A =back \b/x ) {
            next if --$depth == 0;
        }
        elsif ( $depth == 1 && $line =~ m/\A =item \s+ (.*?) \s* \z/sx ) {
            if ( !$only_items || !@items ) {
                push @items, { heading => plain_heading($1), pod => q{} };
                $only_items = 1;
            }
            $items[-1]{pod} .= $line;
            next;
        }
        $only_items = 0 if $line =~ m/\S/x;
        if   ( @items && $depth > 0 ) { $items[-1]{pod} .= $line }
        else                          { $own            .= $line }
    }

    return ( $pod, [] ) if !@items;
    return ( $own, \@items );
}

# Decide which module a file documents, and its abstract.
# Under lib/, the path names the module.  Elsewhere the first package line
# does, and then the NAME section, and then the name of the file.
# @param   path    Str  the path of the file inside its distribution
# @param   source  Str  the text of the file
# @param   pod     Str  its POD, from extract_pod
# @returns List  the module name and the abstract, which may be undef
# @example my ( $module, $abstract ) = module_name( 'lib/Foo/Bar.pm', $text, $pod );
sub module_name {
    my ( $path, $source, $pod ) = @_;

    my ( $named, $abstract );
    if ( $pod =~ m/^=head1 [ \t]+ NAME [ \t]* \n (.*?) (?:^=|\z)/msx ) {
        my $line = to_chars( plain_heading($1), pod_encoding($pod) );
        ( $named, $abstract ) = $line =~ m/\A (\S+) (?: \s+ -+ \s+ (.*))? \z/sx;
    }

    my $module;
    if ( $path =~ m{(?:\A|/) lib/ (.+) \.(?:pm|pod) \z}x ) {
        ( $module = $1 ) =~ s{/}{::}gx;
    }
    elsif ( $path =~ m/\.pm \z/x && $source =~ m/^ \s* package \s+ ([[:alpha:]_]\w*(?:::\w+)*) /mx ) {
        $module = $1;
    }
    elsif ( defined $named ) {
        $module = $named;
    }
    else {
        ( $module = basename($path) ) =~ s/\.(?:pm|pod|pl) \z//x;
    }
    return ( $module, $abstract );
}

1;

=head1 SYNOPSIS

    use Perldoc::Index::Chunker qw{extract_pod chunk_pod module_name};

    my $text = "package Foo::Bar;\n\n=head1 NAME\n\nFoo::Bar - Things\n\n=cut\n";
    my $pod  = extract_pod($text);
    my ( $module, $abstract ) = module_name( 'lib/Foo/Bar.pm', $text, $pod );
    foreach my $chunk ( @{ chunk_pod($pod) } ) {
        print "$chunk->{section}\n$chunk->{text}\n";
    }

=head1 DESCRIPTION

The index stores the documentation of a module as chunks, one for each
C<=head1> and C<=head2> section, so that a search can return the section that
matches and a reader can ask for one section.  This module makes the chunks.
It reads text and returns data.  It touches no file and no database.

Each chunk is rendered with L<Pod::Text> on its own.  The C<=encoding> of the
file goes with each chunk, so that a chunk after the first one decodes as the
first one does.

=cut
