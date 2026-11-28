package Homelab::DomainAdmin::MaskLabel;
use Mojo::Base -strict;
use Exporter 'import';

our @EXPORT_OK = qw(clean_label is_reserved reserved_labels pick_label);

# Per-user masking domain labels (post-cutover #75): turn a username into a DNS
# label for `<label>.mailmasker.org`, keep it off the reserved names, and make
# it unique. The pure parts live here so homelab-api, homelab-domain-admin and
# the backfill all agree; the DB collision check is injected as a callback.

# Labels never assigned to a user and never selectable. Every explicit name
# under mailmasker.org (so a personal domain can't shadow a real service) plus
# the standard mail/system labels. Keep this the single source of truth.
my @RESERVED = qw(
    api blockemail calendar developer dev drive invite login mail myaccount
    account notes ns1 ns2 ns3 ns-test search smtp static www imap pop pop3
    office test dmarc-reports autodiscover autoconfig mta-sts admin postmaster
    abuse webmail hostmaster root noc security no-reply noreply bimi domainkey
);
my %RESERVED = map { ($_ => 1) } @RESERVED;

sub reserved_labels { return @RESERVED }

sub is_reserved {
    my ($label) = @_;
    $label = lc($label // '');
    return 1 if $RESERVED{$label};
    # any underscore-prefixed name (_dmarc, _domainkey, _bimi, ...) is reserved
    return 1 if $label =~ /^_/;
    return 0;
}

# Derive a DNS label from a username: lowercase, every character that is not
# [a-z0-9-] becomes '-', collapse and trim dashes, cap at the 63-char DNS limit.
# A DNS label may not start or end with '-' and may not be empty, so a username
# that cleans to nothing falls back to 'user' (the picker then de-dups it).
sub clean_label {
    my ($username) = @_;
    my $label = lc($username // '');
    $label =~ s/[^a-z0-9-]+/-/g;
    $label =~ s/-+/-/g;
    $label =~ s/^-+//;
    $label =~ s/-+$//;
    $label = substr($label, 0, 63) if length($label) > 63;
    $label =~ s/-+$//;            # a trailing '-' could reappear after the cut
    $label = 'user' if $label eq '';
    return $label;
}

# Given a base label and a coderef `$taken->($label)` that returns true when a
# label is already in use, return the first free, non-reserved label:
# base, base2, base3, ... (the integer goes on the end, per Gardner 2026-11-28).
sub pick_label {
    my ($base, $taken) = @_;
    $base = clean_label($base);
    my $label = $base;
    my $n = 1;
    while (is_reserved($label) || $taken->($label)) {
        $n++;
        # keep the whole thing within 63 chars even with the suffix
        my $suffix = $n;
        my $room = 63 - length($suffix);
        my $trimmed = length($base) > $room ? substr($base, 0, $room) : $base;
        $trimmed =~ s/-+$//;
        $label = $trimmed . $suffix;
    }
    return $label;
}

1;

=head1 NAME

Homelab::DomainAdmin::MaskLabel - username -> `<label>.mailmasker.org` DNS label rules

=head1 DESCRIPTION

Shared, mostly-pure helpers for the per-user masking domain feature
(post-cutover #75): C<clean_label> turns a username into a DNS label,
C<is_reserved> guards the service and system names, and C<pick_label> resolves
collisions by appending an integer. The database existence check is passed to
C<pick_label> as a callback so this module stays dependency-free and testable.

=cut
