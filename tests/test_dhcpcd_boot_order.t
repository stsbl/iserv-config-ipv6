use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use Path::Tiny;

my $tmp = tempdir(CLEANUP => 1);
path("$tmp/systemctl")->spew_utf8(<<'SH');
#!/bin/sh
# A synchronous request would wait for the network service running this hook.
case " $* " in
  *' --no-block try-restart dhcpcd.service '*) exit 0 ;;
  *) exit 42 ;;
esac
SH
path("$tmp/grep")->spew_utf8("#!/bin/sh\nexit 0\n");
chmod 0755, "$tmp/systemctl", "$tmp/grep";
local $ENV{PATH} = "$tmp:$ENV{PATH}";
local @ENV{qw(PHASE ADDRFAM METHOD IFACE)} = qw(post-up inet6 manual lan0);

for my $hook (
    'iconf/etc/network/if-up.d/zzz_iserv-ipv6/30config-ipv6',
    'iconf/etc/ppp/ip-up.d/iserv/80config-ipv6',
) {
    # set -e also catches a failed command hidden by the final status message.
    system('sh', '-e', $hook);
    is($? >> 8, 0, "$hook requests a nonblocking restart only if dhcpcd is running");
}

my $ppp = path('iconf/etc/network/if-up.d/iserv/60config-ipv6_ppp')->slurp_utf8;
my @restarts = $ppp =~ /^(\s*systemctl[^\n]*restart[^\n]*)/mg;
is(scalar @restarts, 2, 'both PPP accept_ra restart paths are covered');
like($_, qr/--no-block try-restart dhcpcd\.service/, 'PPP restart is nonblocking and preserves a stopped dhcpcd') for @restarts;

my $dropin = 'systemd/dhcpcd.service.d/config-ipv6.conf';
ok(-f $dropin, 'static ordering drop-in is packaged under lib/systemd/system');
if (-f $dropin) {
    my $unit = path($dropin)->slurp_utf8;
    like($unit, qr/^After=networking\.service$/m, 'dhcpcd waits for ifupdown completion');
    like($unit, qr/^Before=network-online\.target$/m, 'online waits for dhcpcd start completion');
}

# Include the vendor ordering that exposed the cycle on Debian's dhcpcd.
# Verify a complete boot transaction rather than only matching our drop-in.
SKIP: {
    system('sh', '-c', 'command -v systemd-analyze >/dev/null 2>&1');
    skip 'systemd-analyze is unavailable', 3 if $?;
    my $root = "$tmp/units";
    path($root)->mkpath;
    path("$root/dhcpcd.service")->spew_utf8("[Unit]\nDefaultDependencies=no\nWants=network.target\nBefore=network.target\n[Service]\nType=forking\nExecStart=/bin/true\n");
    path("$root/dhcpcd.service.d")->mkpath;
    path("$root/dhcpcd.service.d/config-ipv6.conf")->spew_utf8(path($dropin)->slurp_utf8);
    path("$root/networking.service")->spew_utf8("[Unit]\nDefaultDependencies=no\nWants=network.target\nBefore=network.target network-online.target\n[Service]\nType=oneshot\nExecStart=/bin/true\n");
    path("$root/network.target")->spew_utf8("[Unit]\nDefaultDependencies=no\n");
    path("$root/network-online.target")->spew_utf8("[Unit]\nDefaultDependencies=no\nAfter=network.target\nWants=networking.service dhcpcd.service\n");
    local $ENV{SYSTEMD_UNIT_PATH} = $root;
    my $output = qx{systemd-analyze verify dhcpcd.service networking.service network-online.target 2>&1};
    is($? >> 8, 0, 'vendor dhcpcd and ifupdown units verify successfully') or diag $output;
    unlike($output, qr/ordering cycle/i, 'boot transaction has no ordering cycle');
    path("$root/dhcpcd.service.d/config-ipv6.conf")->append_utf8("After=network.target\n");
    $output = qx{systemd-analyze verify dhcpcd.service networking.service network-online.target 2>&1};
    like($output, qr/ordering cycle/i, 'negative control fails because of the ordering cycle');
}

done_testing;
