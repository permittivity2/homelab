use Mojo::Base -strict;
use Test::More;
use Homelab::DomainAdmin::MaskLabel qw(clean_label is_reserved pick_label);

# post-cutover #75: username -> <label>.mailmasker.org label rules.

# clean_label: lowercase, non [a-z0-9-] -> '-', collapse + trim, 63 cap.
is clean_label('permittivity'), 'permittivity', 'plain username unchanged';
is clean_label('Foo_Bar'),      'foo-bar',      'underscore + case -> foo-bar';
is clean_label('foo.bar'),      'foo-bar',      'dot -> dash';
is clean_label('a..b__c'),      'a-b-c',        'runs of separators collapse';
is clean_label('_leading_'),    'leading',      'leading/trailing separators trimmed';
is clean_label('jeff+news'),    'jeff-news',    'plus -> dash';
is clean_label(''),             'user',         'empty -> user fallback';
is clean_label('---'),          'user',         'all separators -> user fallback';
is length(clean_label('x' x 200)), 63,          'capped at the 63-char DNS limit';
unlike clean_label('x' x 200), qr/-$/,          'no trailing dash after the cap';

# is_reserved: service names, system names, underscore-prefixed.
ok is_reserved('mail'),       'mail reserved';
ok is_reserved('MyAccount'),  'reserved is case-insensitive';
ok is_reserved('_dmarc'),     'underscore-prefixed reserved';
ok is_reserved('postmaster'), 'standard mailbox reserved';
ok !is_reserved('permittivity'), 'an ordinary label is not reserved';

# pick_label: first free, non-reserved; integer suffix on collision.
my %taken = (permittivity => 1, 'foo-bar' => 1, 'foo-bar2' => 1);
my $exists = sub { $taken{ $_[0] } };
is pick_label('newuser', $exists),      'newuser',  'free label taken as-is';
is pick_label('permittivity', $exists), 'permittivity2', 'collision -> append 2';
is pick_label('foo-bar', $exists),      'foo-bar3', 'skips taken foo-bar and foo-bar2 -> foo-bar3';
is pick_label('mail', $exists),         'mail2',    'reserved base -> mail2 (never the bare reserved name)';
is pick_label('Foo.Bar', $exists),      'foo-bar3', 'base is cleaned before de-dup';

# a 63-char base that collides still fits with the suffix
my $long = 'a' x 63;
my %t2 = ($long => 1);
my $got = pick_label($long, sub { $t2{ $_[0] } });
ok length($got) <= 63, 'suffixed long label stays within 63 chars';
like $got, qr/2$/, 'long label got the 2 suffix';

done_testing;
