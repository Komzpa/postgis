use strict;
use warnings;
use File::Spec;

our ($OPT_SCHEMA, $TOP_SOURCEDIR);

my $loader = raster2pgsql();
my $singular_source = File::Spec->catfile(
	$TOP_SOURCEDIR, 'raster', 'test', 'regress', 'loader', 'LoaderStopsOnSingularAlignment.vrt');
my $pipe;
open($pipe, '-|', $loader, '-l', '2', $singular_source, $singular_source,
	"$OPT_SCHEMA.singular_alignment") or die "Could not start raster2pgsql: $!";
while (<$pipe>) { }
close($pipe);
my $status = $?;
die "raster2pgsql should stop on the singular raster alignment" if $status == 0;
die "raster2pgsql did not exit normally" if $status == -1 || ($status & 127);

1;
