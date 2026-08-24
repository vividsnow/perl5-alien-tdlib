#!/usr/bin/perl
use strict;
use warnings;
use Getopt::Long;
use File::Basename qw(dirname);
use File::Spec;
use Cwd ();
use JSON::PP ();
use HTTP::Tiny;
use Digest::SHA ();

my $DIST = Cwd::abs_path(File::Spec->catdir(dirname(__FILE__), File::Spec->updir));
my $PLATFORM_PKG = 'linux-x64-glibc';
my $REGISTRY = 'https://registry.npmjs.org';
my $ARCHIVE  = 'https://github.com/tdlib/td/archive';
my $SCHEME   = 'https://raw.githubusercontent.com/tdlib/td/%s/td/generate/scheme/td_api.tl';

my %opt;
GetOptions(\%opt, 'apply', 'master', 'consumer=s', 'help') or usage(2);
usage(0) if $opt{help};

sub usage {
    my ($rc) = @_;
    print <<'END';
bump-tdlib.pl -- report, or apply, a TDLib pin bump for Alien::TDLib

  perl maint/bump-tdlib.pl [--master] [--consumer DIR] [--apply]

Resolves the newest TDLib the prebuilt-tdlib project has published, compares it
with the pin, and diffs the parts of td_api.tl this distribution's consumers
actually use. npm is the version signal because tdlib/td publishes no releases
and its newest tag is v1.8.0: each npm package records the TDLib commit it was
built from, so it is a curated pointer rather than a moving branch.

  --master        use tdlib/td master HEAD instead. Not recommended as a pin:
                  master is built and smoke-tested nowhere, and moves daily.
  --consumer DIR  a checkout whose sources define the schema surface to diff.
                  Defaults to a sibling EV-Telegram-TDLib if present.
  --apply         rewrite the pin constants and the source digest. Without it
                  nothing is written.

Exit status: 0 up to date, 1 a newer version exists, 2 an error.
END
    exit $rc;
}

my $http = HTTP::Tiny->new(timeout => 120, agent => 'bump-tdlib/1.0 ');
my $json = JSON::PP->new;

sub get {
    my ($url, $what) = @_;
    my $r = $http->get($url);
    die "cannot fetch $what ($url): $r->{status} $r->{reason}\n" unless $r->{success};
    return $r->{content};
}

# The baseline is the offline fallback, not a pin: installs follow the newest
# published release unless ALIEN_TDLIB_VERSION says otherwise.
sub read_pin {
    my %pin;
    my $res = "$DIST/inc/Alien/TDLib/Resolve.pm";
    open my $fh, '<', $res or die "cannot read $res: $!\n";
    my $src = do { local $/; <$fh> };
    close $fh;
    ($pin{npm})     = $src =~ /\$FALLBACK_NPM\s*=\s*'([^']+)'/;
    ($pin{commit})  = $src =~ /\$FALLBACK_COMMIT\s*=\s*'([^']+)'/;
    ($pin{version}) = $src =~ /\$FALLBACK_VERSION\s*=\s*'([^']+)'/;

    open my $af, '<', "$DIST/alienfile" or die "cannot read alienfile: $!\n";
    my $a = do { local $/; <$af> };
    close $af;
    ($pin{sha256}) = $a =~ /\$ARCHIVE_SHA256\s*=\s*'([0-9a-f]{64})'/;

    for (qw(npm commit version sha256)) {
        defined $pin{$_} or die "cannot find the $_ fallback\n";
    }
    return \%pin;
}

sub candidate_from_npm {
    my $meta = $json->decode(get("$REGISTRY/\@prebuilt-tdlib/$PLATFORM_PKG", 'npm metadata'));
    my $latest = $meta->{'dist-tags'}{latest} or die "npm metadata has no latest dist-tag\n";
    my $v = $meta->{versions}{$latest} or die "npm has no version $latest\n";
    my $td = $v->{tdlib}
        or die "npm package $latest does not record the TDLib commit it was built from\n";
    return { npm => $latest, commit => $td->{commit}, version => $td->{version},
             source => "npm \@prebuilt-tdlib/$PLATFORM_PKG" };
}

sub candidate_from_master {
    my $c = $json->decode(get('https://api.github.com/repos/tdlib/td/commits/master',
                              'tdlib/td master'));
    my $sha = $c->{sha} or die "GitHub returned no sha for master\n";
    my $cml = get("https://raw.githubusercontent.com/tdlib/td/$sha/CMakeLists.txt",
                  'CMakeLists.txt');
    my ($version) = $cml =~ /project\(TDLib\s+VERSION\s+(\S+)/;
    return { npm => undef, commit => $sha, version => $version // 'unknown',
             source => 'tdlib/td master' };
}

sub consumer_dir {
    return $opt{consumer} if $opt{consumer};
    my $sib = File::Spec->catdir(dirname($DIST), 'EV-Telegram-TDLib');
    return -d $sib ? $sib : undef;
}

# Every td_api.tl entry whose type name appears in the consumer's sources. A
# bump that leaves these lines alone cannot change a wire shape the consumer
# hardcodes; anything that moves here needs a human.
sub surface {
    my ($schema, $dir) = @_;
    my $blob = '';
    for my $sub (qw(lib t eg)) {
        my $d = File::Spec->catdir($dir, $sub);
        next unless -d $d;
        for my $f (glob("$d/*.pm $d/*.t $d/*.pl $d/*/*.pm $d/*/*/*.pm")) {
            open my $fh, '<', $f or next;
            local $/;
            $blob .= <$fh>;
            close $fh;
        }
    }
    my %used;
    for my $line (split /\n/, $schema) {
        next if $line =~ m{^\s*(?://|$)};
        my ($name) = $line =~ /^(\w+)\s/ or next;
        $used{$name} = $line if $blob =~ /\b\Q$name\E\b/;
    }
    return \%used;
}

# name:type pairs from one td_api.tl line, so a changed type reports which
# field moved rather than a wall of text
sub fields {
    my ($line) = @_;
    $line =~ s/\s*=\s*\w+;\s*$//;
    $line =~ s/^\w+\s*//;
    return map { /^([\w.]+):(.+)$/ ? ($1 => $2) : () } split /\s+/, $line;
}

my $pin  = read_pin();
my $cand = $opt{master} ? candidate_from_master() : candidate_from_npm();

printf "fallback   %-8s %s  (npm %s)\n", $pin->{version}, substr($pin->{commit}, 0, 12), $pin->{npm};
printf "newest     %-8s %s  (%s)\n", $cand->{version}, substr($cand->{commit}, 0, 12), $cand->{source};

if ($cand->{commit} eq $pin->{commit}) {
    print "\nthe fallback is the newest release\n";
    exit 0;
}

my $dir = consumer_dir();
if (!$dir) {
    print "\nno consumer checkout found; skipping the schema-surface diff\n",
          "(pass --consumer DIR to enable it)\n";
} else {
    my $old = surface(get(sprintf($SCHEME, $pin->{commit}),  'pinned td_api.tl'),    $dir);
    my $new = surface(get(sprintf($SCHEME, $cand->{commit}), 'candidate td_api.tl'), $dir);

    my @changed = grep { !exists $new->{$_} || $new->{$_} ne $old->{$_} } sort keys %$old;

    printf "\nschema surface: %d types used by %s\n", scalar(keys %$old), $dir;
    if (!@changed) {
        print "no used type changed -- the bump looks mechanical\n";
    } else {
        printf "%d used type(s) CHANGED -- review each before bumping:\n\n", scalar @changed;
        for my $t (@changed) {
            if (!exists $new->{$t}) {
                print "  $t: REMOVED\n\n";
                next;
            }
            my %was = fields($old->{$t});
            my %now = fields($new->{$t});
            my @gone  = grep { !exists $now{$_} } sort keys %was;
            my @added = grep { !exists $was{$_} } sort keys %now;
            my @typed = grep { exists $now{$_} && $now{$_} ne $was{$_} } sort keys %was;
            print "  $t\n";
            print "    - $_:$was{$_}\n" for @gone;
            print "    + $_:$now{$_}\n" for @added;
            print "    ! $_: $was{$_} -> $now{$_}\n" for @typed;
            print "    (reordered or result type changed)\n"
                unless @gone || @added || @typed;
            print "\n";
        }
    }
}

if (!$opt{apply}) {
    print "\nnothing written (--apply to advance the offline fallback)\n";
    exit 1;
}

print "\nfetching the source archive to record its digest...\n";
my $sha = Digest::SHA->new(256)
    ->add(get("$ARCHIVE/$cand->{commit}.tar.gz", 'source archive'))->hexdigest;
print "sha256 $sha\n";

my @done;
sub rewrite {
    my ($file, @subs) = @_;
    open my $fh, '<', $file or die "cannot read $file: $!\n";
    my $src = do { local $/; <$fh> };
    close $fh;
    my $n = 0;
    for my $s (@subs) {
        my ($re, $to) = @$s;
        $n++ if $src =~ s/$re/$to/e;
    }
    open my $out, '>', $file or die "cannot write $file: $!\n";
    print $out $src;
    close $out;
    push @done, sprintf('%s (%d)', ($file =~ m{([^/]+)$})[0], $n);
}

my $npm = $cand->{npm} // $pin->{npm};
rewrite("$DIST/inc/Alien/TDLib/Resolve.pm",
    [qr/(\$FALLBACK_NPM\s*=\s*')[^']+/,     sub { "$1$npm" }],
    [qr/(\$FALLBACK_COMMIT\s*=\s*')[^']+/,  sub { "$1$cand->{commit}" }],
    [qr/(\$FALLBACK_VERSION\s*=\s*')[^']+/, sub { "$1$cand->{version}" }],
    [qr/(\$FALLBACK_SHA256\s*=\s*')[0-9a-f]{64}/, sub { "$1$sha" }],
);
rewrite("$DIST/alienfile",
    [qr/(\$ARCHIVE_SHA256\s*=\s*')[0-9a-f]{64}/, sub { "$1$sha" }],
);

print 'rewrote: ', join(', ', @done), "\n";
print <<"END";

Still needs a human:
  - MIN_VERSION in Version.pm is the oldest checked release; raise it only
    after the diff above says the older shapes are gone.
  - prebuilt/tdjson_export.h is vendored; re-check it against the new tree.
  - run both test suites.
END
exit 1;
