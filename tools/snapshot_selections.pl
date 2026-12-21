#!/usr/bin/perl

# Copyright 2026 (C) LMSCLoud GmbH
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program comes with ABSOLUTELY NO WARRANTY;

=head1 NAME

snapshot_selections.pl

=head1 DESCRIPTION

Read-only script for ONE Koha instance. It determines, with the INSTALLED version of the plugin
(the class PatronSearch), which users are selected by each group of user selections of each rule
and writes the result to a file. Nothing is changed in the database and no claim is executed.

Run it before and after the plugin update on the same day (the selections depend on the current
date) and compare the two files:

    koha-shell <instance> -c "perl /tmp/snapshot_selections.pl /tmp/selections_before.tsv"
    ... update the plugin, restart Koha ...
    koha-shell <instance> -c "perl /tmp/snapshot_selections.pl /tmp/selections_after.tsv"
    koha-shell <instance> -c "perl /tmp/snapshot_selections.pl --compare /tmp/selections_before.tsv /tmp/selections_after.tsv"

The comparison lists, for each rule and group, the users that are no longer selected and the users
that are newly selected. It exits with 1 if there are differences.

This is the exact effect on the selection (including the other selections of a group). The
checks of the claiming run itself (existing claims, paused claims, no-claim configurations)
are not part of it.

=cut

use Modern::Perl;
use utf8;

use C4::Context;
use JSON;

binmode( STDOUT, ':encoding(UTF-8)' );

if ( @ARGV && $ARGV[0] eq '--compare' ) {
    exit compareSnapshots( $ARGV[1], $ARGV[2] );
}

my $file = $ARGV[0] or die "Usage: $0 <output file>   or   $0 --compare <before> <after>\n";

# make the plugin classes available
my $pluginDirs = C4::Context->config('pluginsdir');
unshift @INC, grep { defined($_) && -d $_ } ( ref($pluginDirs) eq 'ARRAY' ? @$pluginDirs : ($pluginDirs) );
require Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::PatronSearch;

my $dbh = C4::Context->dbh;
my ($hasRules) = $dbh->selectrow_array(
    q{SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = 'lmsc_late_payment_claim_rules'}
);
if ( !$hasRules ) {
    say "Plugin nicht installiert, nichts zu tun";
    exit 0;
}

my $json   = JSON->new;
my $search = Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::PatronSearch->new();
my $rules  = $dbh->selectall_arrayref(
    q{SELECT id, branchcode, categorycode, level, patron_selections FROM lmsc_late_payment_claim_rules WHERE level >= 1 ORDER BY branchcode, categorycode, level},
    { Slice => {} }
);

open( my $out, '>:encoding(UTF-8)', $file ) or die "Cannot write $file: $!\n";
my $lines = 0;
foreach my $rule (@$rules) {
    my $groups = eval { $json->decode( $rule->{patron_selections} ) };
    if ( $@ || ref($groups) ne 'ARRAY' ) {
        say $out join( "\t", $rule->{id}, '-', 'ERROR', 'patron_selections nicht lesbar' );
        $lines++;
        next;
    }
    my $g = 0;
    foreach my $group (@$groups) {
        $g++;
        next if ( ref($group) ne 'ARRAY' || scalar(@$group) == 0 );
        my $patrons = eval {
            $search->getPatronList( $rule->{branchcode} // '*', $rule->{categorycode} // '*', $rule->{level}, $group );
        };
        if ($@) {
            my $err = $@;
            $err =~ s/\s+/ /g;
            say $out join( "\t", $rule->{id}, $g, 'ERROR', substr( $err, 0, 300 ) );
            $lines++;
            next;
        }
        my @ids = sort { $a <=> $b } map { $_->{patron_id} } @$patrons;
        say $out join( "\t",
            $rule->{id}, $g, scalar(@ids),
            'Bibliothek ' . ( $rule->{branchcode} // '*' ) . ', Kategorie ' . ( $rule->{categorycode} // '*' ) . ', Stufe ' . $rule->{level},
            join( ',', @ids ) );
        $lines++;
    }
}
close($out);
say "$lines Zeile(n) nach $file geschrieben";
exit 0;

sub readSnapshot {
    my ($name) = @_;
    open( my $in, '<:encoding(UTF-8)', $name ) or die "Cannot read $name: $!\n";
    my $data = {};
    while ( my $line = <$in> ) {
        chomp $line;
        my ( $rule, $group, $count, $label, $ids ) = split( /\t/, $line, 5 );
        $data->{"$rule/$group"} = {
            label => $label,
            count => $count,
            ids   => { map { $_ => 1 } grep { length($_) } split( /,/, $ids // '' ) },
            error => ( $count eq 'ERROR' ? $label : undef ),
        };
    }
    close($in);
    return $data;
}

sub compareSnapshots {
    my ( $beforeFile, $afterFile ) = @_;
    die "Usage: $0 --compare <before> <after>\n" if ( !$beforeFile || !$afterFile );

    my $before = readSnapshot($beforeFile);
    my $after  = readSnapshot($afterFile);
    my $differences = 0;

    foreach my $key ( sort keys %{ { %$before, %$after } } ) {
        my ( $old, $new ) = ( $before->{$key}, $after->{$key} );
        if ( !$old || !$new ) {
            say "Regel/Gruppe $key: nur in " . ( $old ? 'der Datei vorher' : 'der Datei nachher' ) . " vorhanden";
            $differences++;
            next;
        }
        if ( $old->{error} || $new->{error} ) {
            if ( ( $old->{error} // '' ) ne ( $new->{error} // '' ) ) {
                say "Regel/Gruppe $key: Fehler vorher '" . ( $old->{error} // '-' ) . "', nachher '" . ( $new->{error} // '-' ) . "'";
                $differences++;
            }
            next;
        }
        my @removed = sort { $a <=> $b } grep { !exists( $new->{ids}->{$_} ) } keys %{ $old->{ids} };
        my @added   = sort { $a <=> $b } grep { !exists( $old->{ids}->{$_} ) } keys %{ $new->{ids} };
        next if ( !@removed && !@added );
        $differences++;
        say "Regel/Gruppe $key ($old->{label}): vorher $old->{count}, nachher $new->{count} Benutzer";
        say "    nicht mehr selektiert (" . scalar(@removed) . "): " . join( ',', @removed ) if (@removed);
        say "    neu selektiert (" . scalar(@added) . "): " . join( ',', @added ) if (@added);
    }
    say $differences ? "ERGEBNIS: $differences Regel(n)/Gruppe(n) mit Unterschieden" : "ERGEBNIS: keine Unterschiede";
    return $differences ? 1 : 0;
}
