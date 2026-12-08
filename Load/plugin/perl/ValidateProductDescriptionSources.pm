package ApiCommonData::Load::Plugin::ValidateProductDescriptionSources;
@ISA = qw(GUS::PluginMgr::Plugin);

use strict;
use GUS::PluginMgr::Plugin;

my $purposeBrief = <<PURPOSEBRIEF;
Fail loudly if this organism has a gene/transcript product-description source the ranking hierarchy doesn't know about.
PURPOSEBRIEF

my $purpose = <<PLUGIN_PURPOSE;
The gene/transcript product-description ranking hierarchy (GeneProduct_p.psql
and TranscriptProduct_p.psql's assigned_by_groups/rule_lookup CTEs) only
ranks assigned_by values it explicitly knows about. An assigned_by value
that isn't in that list doesn't error -- it just falls out of the INNER
JOIN and is silently dropped from ranking, which is exactly how a prior
incident went unnoticed (new sources added after the ARBA ranking tier was
introduced produced wrong product descriptions with no error, for every
affected organism, until a user happened to notice).

This plugin re-checks, for one organism, whether apidb.GeneFeatureProduct
or apidb.TranscriptProduct has any (non-blank) assigned_by value that is
not listed in the known-sources reference file. If it finds one, it fails
the step -- on purpose, so this can never again silently ship wrong
product descriptions for a new source.
PLUGIN_PURPOSE

my $tablesAffected = [];
my $tablesDependedOn = [['ApiDB.GeneFeatureProduct', 'read only'],
                         ['ApiDB.TranscriptProduct', 'read only']];

my $howToRestart = <<PLUGIN_RESTART;
No special restart logic; this plugin makes no database changes. If it
failed because of a genuinely new source, add that source's ranking tier
to GeneProduct_p.psql and TranscriptProduct_p.psql's assigned_by_groups/
rule_lookup CTEs, then add the source to the known-sources reference file,
then rerun this step.
PLUGIN_RESTART

my $failureCases = <<PLUGIN_FAILURE_CASES;
Fails if apidb.GeneFeatureProduct or apidb.TranscriptProduct has any row,
for this organism, whose (non-blank) assigned_by is not present in the
known-sources reference file.
PLUGIN_FAILURE_CASES

my $notes = <<PLUGIN_NOTES;
sourcesFile format: assigned_by_val<TAB>group_name, one per line,
assigned_by_val lowercased; lines starting with # are comments. Only the
first column is used here -- the group_name is informational (it mirrors
assigned_by_groups in the .psql files, for humans updating the file by
hand).
PLUGIN_NOTES

my $documentation = { purpose=>$purpose,
                       purposeBrief=>$purposeBrief,
                       tablesAffected=>$tablesAffected,
                       tablesDependedOn=>$tablesDependedOn,
                       howToRestart=>$howToRestart,
                       failureCases=>$failureCases,
                       notes=>$notes
                     };

my $argsDeclaration =
  [
   fileArg({name           => 'sourcesFile',
            descr          => 'path to the known product-description sources reference file (assigned_by_val<TAB>group_name per line)',
            reqd           => 1,
            mustExist      => 1,
            format         => 'Text',
            constraintFunc => undef,
            isList         => 0, }),
   stringArg({name => 'organismAbbrev',
              descr => 'internal organism abbrev to check',
              constraintFunc => undef,
              reqd => 1,
              isList => 0
             }),
   stringArg({name => 'taxonId',
              descr => 'taxon id of the organism to check',
              constraintFunc => undef,
              reqd => 1,
              isList => 0
             }),
  ];

sub new {
  my ($class) = @_;
  $class = ref $class || $class;

  my $self = bless({}, $class);

  $self->initialize({ requiredDbVersion => 4.0,
                       cvsRevision       => '$Revision$',
                       name              => ref($self),
                       argsDeclaration   => $argsDeclaration,
                       documentation     => $documentation
                     });

  return $self;
}

sub run {
  my ($self) = @_;

  my $sourcesFile = $self->getArg('sourcesFile');
  my $organismAbbrev = $self->getArg('organismAbbrev');
  my $taxonId = $self->getArg('taxonId');

  my %knownSources;
  open(my $fh, '<', $sourcesFile) or $self->error("Cannot open sourcesFile $sourcesFile: $!");
  while (my $line = <$fh>) {
    chomp $line;
    next if $line =~ /^\s*#/;
    next unless length($line);
    my ($assignedByVal) = split(/\t/, $line);
    next unless defined $assignedByVal && length($assignedByVal);
    $knownSources{lc($assignedByVal)} = 1;
  }
  close $fh;

  $self->error("sourcesFile $sourcesFile contained no known sources -- refusing to validate against an empty list")
    unless %knownSources;

  $self->log("Loaded " . scalar(keys %knownSources) . " known product-description sources from $sourcesFile");

  my $dbh = $self->getQueryHandle();

  my $sql = <<SQL;
    SELECT DISTINCT LOWER(gfp.assigned_by) AS assigned_by
    FROM apidb.GeneFeatureProduct gfp, dots.GeneFeature gf, dots.NaSequence nas
    WHERE gfp.na_feature_id = gf.na_feature_id
      AND gf.na_sequence_id = nas.na_sequence_id
      AND nas.taxon_id = ?
      AND gfp.assigned_by IS NOT NULL
      AND TRIM(gfp.assigned_by) != ''

    UNION

    SELECT DISTINCT LOWER(tp.assigned_by) AS assigned_by
    FROM apidb.TranscriptProduct tp, dots.Transcript t, dots.GeneFeature gf, dots.NaSequence nas
    WHERE tp.na_feature_id = t.na_feature_id
      AND t.parent_id = gf.na_feature_id
      AND gf.na_sequence_id = nas.na_sequence_id
      AND nas.taxon_id = ?
      AND tp.assigned_by IS NOT NULL
      AND TRIM(tp.assigned_by) != ''
SQL

  my $stmt = $dbh->prepare($sql);
  $stmt->execute($taxonId, $taxonId) or $self->error($dbh->errstr);

  my @unknownSources;
  while (my ($assignedBy) = $stmt->fetchrow_array()) {
    push(@unknownSources, $assignedBy) unless $knownSources{$assignedBy};
  }
  $stmt->finish();

  if (@unknownSources) {
    my $list = join(', ', sort @unknownSources);
    $self->error(
      "Organism $organismAbbrev (taxon_id $taxonId) has product-description source(s) [$list] "
      . "that are NOT in the known-sources reference file ($sourcesFile) and so are NOT ranked by "
      . "GeneProduct_p.psql/TranscriptProduct_p.psql's assigned_by_groups hierarchy. Add the new "
      . "source's ranking tier to both .psql files' assigned_by_groups/rule_lookup CTEs, then add "
      . "it to $sourcesFile, then rerun this step. Do NOT add it to the sources file without also "
      . "adding its ranking tier -- that would silence this check without fixing the underlying gap."
    );
  }

  $self->log("All product-description sources for organism $organismAbbrev are known. OK.");
}

1;
