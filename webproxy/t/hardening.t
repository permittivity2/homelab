use Mojo::Base -strict;
use Test::More;
use Mojo::File qw(path);

# The http-level hardening snippet (external pentest F5/F6). Asserted here
# because what it fixes -- the nginx version/OS leaking in the Server header,
# and missing baseline security headers -- is only visible from off-network,
# and because the neutral Server identity depends on the headers-more module
# (a package Depends) that a hand edit would silently drop.

my $conf = path(__FILE__)->dirname->sibling('nginx', '01-homelab-hardening.conf');
ok(-f $conf, 'the hardening config ships');
my $raw = $conf->slurp;
# Comments carry the rationale; match on directives only.
my $c = join "\n", grep { !/^\s*#/ } split /\n/, $raw;

like($c, qr/^\s*more_set_headers\s+"Server:\s*Silver Linings, LLC"\s*;/m,
    'Server header replaced with a neutral identity, not the software (hides the version)');
like($c, qr/more_set_headers\s+"Strict-Transport-Security:\s*max-age=\d+/m, 'HSTS set');
like($c, qr/more_set_headers\s+"X-Content-Type-Options:\s*nosniff"/m, 'nosniff set');
like($c, qr/more_set_headers\s+"Referrer-Policy:/m, 'Referrer-Policy set');
unlike($c, qr/\bserver_tokens\b/, 'no server_tokens here -- at http level it duplicates nginx.conf and breaks nginx -t; the Server header replacement is what hides the version');
# http-level: these must apply to every vhost, so no server{} wrapper.
unlike($c, qr/^\s*server\s*\{/m, 'http-level directives, not wrapped in a server block');
# HSTS stays conservative: no includeSubDomains/preload lock-in.
unlike($c, qr/includeSubDomains|preload/, 'HSTS without includeSubDomains/preload (reversible)');

done_testing;
