#!/usr/bin/perl

use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use Cwd qw(getcwd abs_path);
use File::Spec;
use File::Path qw(make_path);

my $script = abs_path(File::Spec->catfile(
	(File::Spec->splitpath(abs_path(__FILE__)))[1], '..', 'git-prompt.pl'
));

# Load the script without running main(). $use_color is frozen at require
# time from $ENV{NO_COLOR}, so scrub it first (scoped, so the ambient env is
# restored for the subprocess tests below) or the color() tests depend on
# whatever NO_COLOR the test runner happened to inherit.
{
	local $ENV{NO_COLOR};
	delete $ENV{NO_COLOR};
	require $script;
}

my $orig_cwd = getcwd();
my $perl     = $^X;

sub git {
	my ($dir, @args) = @_;
	my $cmd = join(" ", map { "'$_'" } @args);
	my $out = `cd '$dir' && git -c user.name=test -c user.email=test\@test -c init.defaultBranch=master $cmd 2>&1`;
	die "git $cmd failed: $out" if $? != 0;
	return $out;
}

sub new_repo {
	my $dir = tempdir(CLEANUP => 1);
	git($dir, 'init', '-q');
	git($dir, 'commit', '-q', '--allow-empty', '-m', 'init');
	return $dir;
}

sub in_dir {
	my ($dir, $code) = @_;
	chdir($dir) or die "chdir $dir: $!";
	my @ret = $code->();
	chdir($orig_cwd);
	return wantarray ? @ret : $ret[0];
}

# Run the script as a subprocess inside a directory
sub run_script {
	my ($dir, @args) = @_;
	my $argstr = join(" ", @args);
	my $out = `cd '$dir' && '$perl' '$script' $argstr 2>&1`;
	return $out;
}

###################################################################
# argv
###################################################################

{
	is_deeply(argv(), {}, 'argv: no args gives empty hash');

	is_deeply(argv('--no-color'), { 'no-color' => 1 }, 'argv: bareword flag');

	is_deeply(argv('-debug'), { debug => 1 }, 'argv: single-dash flag');

	is_deeply(argv('--json', '--no-color'), { json => 1, 'no-color' => 1 }, 'argv: two flags');

	is_deeply(argv('--foo', 'bar'), { foo => 'bar' }, 'argv: key with value');

	is_deeply(argv('--foo', 'bar', '--baz'), { foo => 'bar', baz => 1 }, 'argv: value then flag');

	is_deeply(argv('stray', '--json'), { json => 1 }, 'argv: non-flag tokens are ignored');
}

###################################################################
# color
###################################################################

{
	local $ENV{NO_COLOR};
	delete $ENV{NO_COLOR};

	is(color(45), "\x01\e[0m\x02\x01\e[38;5;45m\x02", 'color: 256-color escape wrapped in ignore markers');
	is(color(), "\x01\e[0m\x02", 'color: undef gives reset escape');
}

###################################################################
# sanitize_for_terminal
###################################################################

{
	ok(!defined(sanitize_for_terminal(undef)), 'sanitize: undef stays undef');
	is(sanitize_for_terminal('master'), 'master', 'sanitize: plain branch unchanged');
	is(sanitize_for_terminal("caf\x{e9}"), "caf\x{e9}", 'sanitize: accented letter preserved');
	is(sanitize_for_terminal("\x{65e5}\x{672c}"), "\x{65e5}\x{672c}", 'sanitize: CJK preserved');
	is(sanitize_for_terminal("a\x1b[31mb"), 'a?[31mb', 'sanitize: ESC replaced');
	is(sanitize_for_terminal("a\x07b\x0bc\rd\ne\tf\x00g\x7fh"), 'a?b?c?d?e?f?g?h', 'sanitize: ASCII controls replaced');
	is(sanitize_for_terminal("a\x{85}b\x{9b}c\x{9f}d"), 'a?b?c?d', 'sanitize: C1 controls replaced');
	is(sanitize_for_terminal("a\x{202e}b\x{2066}c\x{200f}d\x{61c}e\x{200e}f"), 'a?b?c?d?e?f', 'sanitize: BiDi controls replaced');

	my $once = sanitize_for_terminal("a\x1bb\x{202e}c");
	is($once, 'a?b?c', 'sanitize: mixed controls replaced');
	is(sanitize_for_terminal($once), $once, 'sanitize: idempotent');
	is(sanitize_for_terminal("\x1b\x07"), '??', 'sanitize: all-control string stays non-empty');
}

###################################################################
# find_gitdir
###################################################################

{
	local $ENV{GIT_DIR};
	delete $ENV{GIT_DIR};

	my $repo = new_repo();

	my $found = in_dir($repo, sub { find_gitdir() });
	is(abs_path($found), abs_path("$repo/.git"), 'find_gitdir: plain repo root');

	make_path("$repo/a/b");
	$found = in_dir("$repo/a/b", sub { find_gitdir() });
	is(abs_path($found), abs_path("$repo/.git"), 'find_gitdir: from a subdirectory walks up');

	my $wt = tempdir(CLEANUP => 1) . "/wt";
	git($repo, 'worktree', 'add', '-q', $wt);
	$found = in_dir($wt, sub { find_gitdir() });
	like($found, qr{/\.git/worktrees/wt$}, 'find_gitdir: linked worktree follows .git file');

	my $nogit = tempdir(CLEANUP => 1);
	my $none = in_dir($nogit, sub { find_gitdir() });
	ok(!defined($none) || $none !~ /\.git/, 'find_gitdir: no repo returns no git dir');

	{
		local $ENV{GIT_DIR} = "$repo/.git";
		$found = in_dir($nogit, sub { find_gitdir() });
		is($found, "$repo/.git", 'find_gitdir: honors absolute GIT_DIR');
	}
}

###################################################################
# get_git_info
###################################################################

{
	local $ENV{GIT_DIR};
	delete $ENV{GIT_DIR};

	# Outside any repo
	my $nogit = tempdir(CLEANUP => 1);
	my $none = in_dir($nogit, sub { get_git_info() });
	is($none, 0, 'get_git_info: outside a repo returns 0');

	# Clean repo
	my $repo = new_repo();
	my $i = in_dir($repo, sub { get_git_info() });
	is($i->{branch}, 'master', 'get_git_info: branch name');
	is($i->{dirty}, 0, 'get_git_info: clean repo has no dirty files');
	is($i->{clean}, 1, 'get_git_info: clean flag set');
	ok(!exists $i->{position}, 'get_git_info: no upstream means no position');

	# Untracked file counts as dirty
	open my $fh, '>', "$repo/new.txt" or die; close $fh;
	$i = in_dir($repo, sub { get_git_info() });
	is($i->{dirty}, 1, 'get_git_info: untracked file is dirty');
	is($i->{staged}, 0, 'get_git_info: untracked file is not staged');
	is($i->{unstaged}, 0, 'get_git_info: untracked file is not counted as unstaged');
	ok(!exists $i->{clean}, 'get_git_info: clean flag absent when dirty');

	# Staged file
	git($repo, 'add', 'new.txt');
	$i = in_dir($repo, sub { get_git_info() });
	is($i->{dirty}, 1, 'get_git_info: staged file counts as dirty');
	is($i->{staged}, 1, 'get_git_info: staged file counted');
	is($i->{unstaged}, 0, 'get_git_info: fully staged file has no unstaged count');

	# Staged plus further unstaged edits
	open $fh, '>>', "$repo/new.txt" or die; print $fh "more\n"; close $fh;
	$i = in_dir($repo, sub { get_git_info() });
	is($i->{staged}, 1, 'get_git_info: partially staged file still counts as staged');
	is($i->{unstaged}, 1, 'get_git_info: partially staged file counts as unstaged');

	# Detached HEAD
	git($repo, 'checkout', '-q', '--detach');
	$i = in_dir($repo, sub { get_git_info() });
	is($i->{branch}, 'DETACHED_HEAD', 'get_git_info: detached HEAD sentinel');
	git($repo, 'checkout', '-q', 'master');

	# Merge conflict
	my $conf = new_repo();
	open $fh, '>', "$conf/f.txt" or die; print $fh "base\n"; close $fh;
	git($conf, 'add', 'f.txt');
	git($conf, 'commit', '-q', '-m', 'base');
	git($conf, 'checkout', '-q', '-b', 'other');
	open $fh, '>', "$conf/f.txt" or die; print $fh "other\n"; close $fh;
	git($conf, 'commit', '-q', '-am', 'other');
	git($conf, 'checkout', '-q', 'master');
	open $fh, '>', "$conf/f.txt" or die; print $fh "master\n"; close $fh;
	git($conf, 'commit', '-q', '-am', 'master');
	`cd '$conf' && git -c user.name=t -c user.email=t\@t merge other >/dev/null 2>&1`;
	$i = in_dir($conf, sub { get_git_info() });
	is($i->{merge_conflict}, 1, 'get_git_info: unmerged entry counted as merge_conflict');
	is($i->{dirty}, 0, 'get_git_info: unmerged entries do not count toward dirty');

	# Rebase in progress. Use a conflicting rebase so the state remains active
	# until we inspect it. This exercises rebase-state detection, restoring the
	# branch name from rebase-merge/head-name, and conflict reporting.
	my $rebase = new_repo();
	open $fh, '>', "$rebase/f.txt" or die; print $fh "base\n"; close $fh;
	git($rebase, 'add', 'f.txt');
	git($rebase, 'commit', '-q', '-m', 'base');
	git($rebase, 'checkout', '-q', '-b', 'topic');
	open $fh, '>', "$rebase/f.txt" or die; print $fh "topic\n"; close $fh;
	git($rebase, 'commit', '-q', '-am', 'topic change');
	git($rebase, 'checkout', '-q', 'master');
	open $fh, '>', "$rebase/f.txt" or die; print $fh "master\n"; close $fh;
	git($rebase, 'commit', '-q', '-am', 'master change');
	`cd '$rebase' && git -c user.name=t -c user.email=t\@t rebase topic >/dev/null 2>&1`;
	$i = in_dir($rebase, sub { get_git_info() });
	is($i->{rebasing}, 1, 'get_git_info: detects rebase in progress');
	is($i->{branch}, 'master', 'get_git_info: restores branch name during rebase');
	is($i->{merge_conflict}, 1, 'get_git_info: reports conflicts during rebase');

	# Same conflicting rebase via the legacy --apply backend, which records
	# the branch in rebase-apply/head-name instead of rebase-merge/head-name.
	git($rebase, 'rebase', '--abort');
	git($rebase, 'checkout', '-q', 'topic');
	`cd '$rebase' && git -c user.name=t -c user.email=t\@t rebase --apply master >/dev/null 2>&1`;
	$i = in_dir($rebase, sub { get_git_info() });
	is($i->{rebasing}, 1, 'get_git_info: detects rebase --apply in progress');
	is($i->{branch}, 'topic', 'get_git_info: restores branch name during rebase --apply');
	is($i->{merge_conflict}, 1, 'get_git_info: reports conflicts during rebase --apply');

	# A rebase that started from a detached HEAD has no branch to restore:
	# both backends write the literal "detached HEAD" to head-name, and the
	# DETACHED_HEAD sentinel must survive instead of leaking that string.
	git($rebase, 'rebase', '--abort');
	git($rebase, 'checkout', '-q', '--detach', 'topic');
	`cd '$rebase' && git -c user.name=t -c user.email=t\@t rebase --apply master >/dev/null 2>&1`;
	$i = in_dir($rebase, sub { get_git_info() });
	is($i->{rebasing}, 1, 'get_git_info: detects detached rebase --apply in progress');
	is($i->{branch}, 'DETACHED_HEAD', 'get_git_info: detached rebase --apply keeps DETACHED_HEAD sentinel');

	git($rebase, 'rebase', '--abort');
	`cd '$rebase' && git -c user.name=t -c user.email=t\@t rebase master >/dev/null 2>&1`;
	$i = in_dir($rebase, sub { get_git_info() });
	is($i->{rebasing}, 1, 'get_git_info: detects detached rebase in progress');
	is($i->{branch}, 'DETACHED_HEAD', 'get_git_info: detached rebase keeps DETACHED_HEAD sentinel');

	# Rebase state detection must use the actual git dir from a subdirectory
	# and from a linked worktree, not assume a .git directory in the CWD.
	make_path("$rebase/subdir");
	$i = in_dir("$rebase/subdir", sub { get_git_info() });
	is($i->{rebasing}, 1, 'get_git_info: detects rebase from a subdirectory');

	my $rebase_wt = tempdir(CLEANUP => 1) . "/rebase-wt";
	my $wt_source = new_repo();
	git($wt_source, 'worktree', 'add', '-q', $rebase_wt);
	$i = in_dir($rebase_wt, sub { get_git_info() });
	ok(!$i->{rebasing}, 'get_git_info: linked worktree without rebase is not rebasing');

	# Control/BiDi characters in branch names. ASCII controls cannot be created
	# via git (check-ref-format rejects them, and a crafted .git/HEAD makes
	# porcelain report "(unknown)"), but bytes >= 0x80 are git-legal: a branch
	# containing U+202E (bytes E2 80 AE) is happily created and reported raw.
	my $bidi_repo = new_repo();
	git($bidi_repo, 'checkout', '-q', '-b', "fix\xe2\x80\xaetxt");
	$i = in_dir($bidi_repo, sub { get_git_info() });
	is($i->{branch}, 'fix?txt', 'get_git_info: BiDi control in branch name replaced with ?');

	# rebase-merge/head-name is read by the script itself, never validated by
	# git, so a crafted repo can put a full ESC sequence there.
	my $evil_hn = new_repo();
	git($evil_hn, 'checkout', '-q', '--detach');
	make_path("$evil_hn/.git/rebase-merge");
	open $fh, '>', "$evil_hn/.git/rebase-merge/head-name" or die $!;
	print $fh "refs/heads/evil\x1b]52;c;SGVsbG8=\x07pwn\n";
	close $fh;
	$i = in_dir($evil_hn, sub { get_git_info() });
	is($i->{branch}, 'evil?]52;c;SGVsbG8=?pwn', 'get_git_info: escape sequence in head-name replaced with ?');

	# Ahead and behind of upstream, including diverged
	my $up = tempdir(CLEANUP => 1) . "/up.git";
	git(tempdir(CLEANUP => 1), 'init', '-q', '--bare', $up);
	my $ahead = new_repo();
	git($ahead, 'remote', 'add', 'origin', $up);
	git($ahead, 'push', '-q', '-u', 'origin', 'master');

	git($ahead, 'commit', '-q', '--allow-empty', '-m', 'local');
	$i = in_dir($ahead, sub { get_git_info() });
	is($i->{ahead}, 1, 'get_git_info: ahead count');
	ok(!exists $i->{behind}, 'get_git_info: behind absent when zero');
	is($i->{position}, '+1', 'get_git_info: position string when only ahead');

	# Make the remote diverge
	my $other = tempdir(CLEANUP => 1) . "/other";
	git(tempdir(CLEANUP => 1), 'clone', '-q', $up, $other);
	git($other, 'commit', '-q', '--allow-empty', '-m', 'remote');
	git($other, 'push', '-q', 'origin', 'master');
	git($ahead, 'fetch', '-q', 'origin');
	$i = in_dir($ahead, sub { get_git_info() });
	is($i->{ahead}, 1, 'get_git_info: diverged ahead count kept');
	is($i->{behind}, 1, 'get_git_info: diverged behind count kept');
	is($i->{position}, '+1 -1', 'get_git_info: position shows both counts when diverged');
}

###################################################################
# Full script output (subprocess)
###################################################################

{
	local $ENV{NO_COLOR};
	delete $ENV{NO_COLOR};

	my $nogit = tempdir(CLEANUP => 1);
	is(run_script($nogit, '--no-color'), '', 'script: prints nothing outside a repo');

	my $repo = new_repo();
	is(run_script($repo, '--no-color'), "Git Branch: (master) \n", 'script: clean repo output');

	open my $fh, '>', "$repo/x.txt" or die; close $fh;
	is(run_script($repo, '--no-color'), "Git Branch: (master) [1]\n", 'script: dirty count in brackets');

	my $json = run_script($repo, '--json');
	like($json, qr/"branch":"master"/, 'script: --json includes branch');
	like($json, qr/"dirty":1/, 'script: --json includes dirty count');

	my $color = run_script($repo);
	like($color, qr/\e\[38;5;45m/, 'script: color on by default');

	my $nocolor_env = do {
		local $ENV{NO_COLOR} = '1';
		run_script($repo);
	};
	unlike($nocolor_env, qr/\e\[/, 'script: NO_COLOR env disables color');

	my $empty_env = do {
		local $ENV{NO_COLOR} = '';
		run_script($repo);
	};
	like($empty_env, qr/\e\[/, 'script: empty NO_COLOR does not disable color');

	# Sanitization end to end. --no-color means any ESC in the output can only
	# have come from the branch name, not from color().
	my $bidi_prompt_repo = new_repo();
	git($bidi_prompt_repo, 'checkout', '-q', '-b', "fix\xe2\x80\xaetxt");
	is(run_script($bidi_prompt_repo, '--no-color'), "Git Branch: (fix?txt) \n", 'script: BiDi control in branch shown as ?');
	like(run_script($bidi_prompt_repo, '--json'), qr/"branch":"fix\?txt"/, 'script: --json branch is sanitized too');

	my $evil_hn_repo = new_repo();
	git($evil_hn_repo, 'checkout', '-q', '--detach');
	make_path("$evil_hn_repo/.git/rebase-merge");
	open my $evil_fh, '>', "$evil_hn_repo/.git/rebase-merge/head-name" or die $!;
	print $evil_fh "refs/heads/evil\x1b]52;c;SGVsbG8=\x07pwn\n";
	close $evil_fh;
	my $evil_out = run_script($evil_hn_repo, '--no-color');
	is($evil_out, "Git Branch: (evil?]52;c;SGVsbG8=?pwn) \n", 'script: head-name escape sequence shown as ?');
	unlike($evil_out, qr/\x1b/, 'script: no ESC from head-name in prompt output');

	# The warn path speaks git's first error line to STDERR. A stub git first
	# on PATH fakes a failure whose message carries ESC, BEL, and the UTF-8
	# bytes of U+202E (avoiding the "not a git repository" wording, which the
	# script treats as the silent no-repo case).
	my $stubbin = tempdir(CLEANUP => 1);
	open my $stub_fh, '>', "$stubbin/git" or die $!;
	print $stub_fh "#!/bin/sh\nprintf 'fatal: bad \\033]52;c;AAAA\\007 \\342\\200\\256junk\\n'\nexit 1\n";
	close $stub_fh;
	chmod 0755, "$stubbin/git" or die $!;

	my $warn_out = do {
		local $ENV{PATH} = "$stubbin:$ENV{PATH}";
		run_script($repo);
	};
	like($warn_out, qr/^git-prompt: fatal: bad \?\]52;c;AAAA\? \?junk$/m, 'script: git error line is sanitized before warn');
	unlike($warn_out, qr/\x1b/, 'script: warn output contains no ESC');
	unlike($warn_out, qr/\xe2\x80\xae/, 'script: warn output contains no BiDi bytes');
}

chdir($orig_cwd);
done_testing();
