package Test::Perldoc::Fixtures;

# ABSTRACT: Build fake CPAN sources for the tests

use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aas';

use Archive::Tar       ();
use Exporter           qw{import};
use File::Basename     qw{dirname};
use File::Path         qw{make_path};
use File::Spec         ();
use IO::Compress::Gzip qw{gzip $GzipError};

our @EXPORT_OK = qw{make_tarball make_packages module_source};

# The text of a module with POD: a NAME, a SYNOPSIS and a METHODS section with
# one method.
# @param   module  Str  the package
# @param   words   Str  words to put in the description of the method
# @returns Str  the source
# @example my $source = module_source( 'Foo::Bar', 'frobnicate' );
sub module_source {
    my ( $module, $words ) = @_;
    return <<"PERL";
package $module;
use strict;

sub new { return bless {}, shift }

1;

=head1 NAME

$module - A module for the tests

=head1 SYNOPSIS

    my \$obj = $module->new();

=head1 METHODS

=head2 new

Makes one, and does $words to it.

=cut
PERL
}

# Write a tarball of files under one top directory, as a CPAN release is.
# @param   file   Str  the path of the tarball, whose directories are made
# @param   top    Str  the top directory in the tarball, such as Foo-Bar-1.0
# @param   files  HashRef  each path under top, mapped to its content
# @param   links  HashRef  each path under top, mapped to the target of a symlink
# @returns Str  the file
# @example make_tarball( "$dir/Foo-1.0.tar.gz", 'Foo-1.0', { 'lib/Foo.pm' => $text } );
sub make_tarball {
    my ( $file, $top, $files, $links ) = @_;
    make_path( dirname($file) );
    my $tar = Archive::Tar->new();
    foreach my $path ( sort keys %{$files} ) {
        my $name = $path =~ m{\A \.\./}x ? $path : "$top/$path";
        $tar->add_data( $name, $files->{$path} );
    }
    foreach my $path ( sort keys %{ $links // {} } ) {
        $tar->add_data( "$top/$path", q{}, { type => Archive::Tar::Constant::SYMLINK(), linkname => $links->{$path} } );
    }
    $tar->write( $file, Archive::Tar::COMPRESS_GZIP() ) or die "Cannot write $file: " . $tar->error() . "\n";
    return $file;
}

# Write modules/02packages.details.txt.gz under a root.
# @param   root  Str  the root of the source
# @param   rows  ArrayRef[ArrayRef]  each module, version and path
# @returns Str  the file
# @example make_packages( $root, [ [ 'Foo', '1.0', 'A/AU/AUTHOR/Foo-1.0.tar.gz' ] ] );
sub make_packages {
    my ( $root, $rows ) = @_;
    my $file = File::Spec->catfile( $root, 'modules', '02packages.details.txt.gz' );
    make_path( dirname($file) );
    my $text = "File:         02packages.details.txt\nLine-Count:   " . scalar( @{$rows} ) . "\n\n";
    $text .= join q{}, map {
        sprintf "%-30s %-8s %s\n",
          map { $_ // 'undef' } @{$_}
    } @{$rows};
    gzip( \$text => $file ) or die "Cannot write $file: $GzipError\n";
    return $file;
}

1;

=head1 DESCRIPTION

Each test builds the source it reads, into a temporary directory, so that no
binary fixture is kept in the repository.

=cut
