// SPDX-License-Identifier: Apache-2.0

package repotest

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// followUpScript is the dependency and security follow-up of SPEC §17.4.
const followUpScript = "scripts/dependabot-copilot.sh"

// runBash runs a repository script in dir and returns its output; it skips where the workflows
// do not run it (Windows) or a tool is missing.
func runBash(t *testing.T, dir, stdin string, env []string, script string, args ...string) (string, error) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("the workflow scripts run on Linux only")
	}
	for _, tool := range []string{"bash", "git", "jq", "awk"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("%s not found", tool)
		}
	}
	cmd := exec.CommandContext(t.Context(), "bash", append([]string{filepath.Join(repoRoot(t), script)}, args...)...)
	cmd.Dir = dir
	cmd.Stdin = strings.NewReader(stdin)
	cmd.Env = append(os.Environ(), env...)
	out, err := cmd.CombinedOutput()
	return string(out), err
}

// diffOf builds a one-hunk unified diff of a file.
func diffOf(file string, lines ...string) string {
	return "diff --git a/" + file + " b/" + file + "\n--- a/" + file + "\n+++ b/" + file +
		"\n@@ -1 +1 @@\n" + strings.Join(lines, "\n") + "\n"
}

// TestFollowUpRoutine covers which dependency updates need more than their version changes.
func TestFollowUpRoutine(t *testing.T) {
	tests := map[string]struct {
		diff    string
		routine bool
	}{
		"minor module":       {diffOf("go.mod", "-\tgithub.com/a/b v1.2.0", "+\tgithub.com/a/b v1.3.0"), true},
		"golang.org/x 0.x":   {diffOf("go.mod", "-\tgolang.org/x/net v0.63.0 // indirect", "+\tgolang.org/x/net v0.64.0 // indirect"), true},
		"other 0.x":          {diffOf("go.mod", "-\tgithub.com/a/b v0.38.0", "+\tgithub.com/a/b v0.39.0"), false},
		"major npm":          {diffOf("web/package.json", `-    "vite": "8.4.0",`, `+    "vite": "9.0.0",`), false},
		"go toolchain":       {diffOf("go.mod", "-toolchain go1.27.4", "+toolchain go1.27.5"), false},
		"another file":       {diffOf("Dockerfile", "-FROM a:1", "+FROM a:2"), false},
		"notices and go.sum": {diffOf("THIRD_PARTY_NOTICES.md", "-a", "+b") + diffOf("go.sum", "-a", "+b"), true},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			out, err := runBash(t, t.TempDir(), tt.diff, nil, followUpScript, "follow-up")
			if err != nil {
				t.Fatalf("%v\n%s", err, out)
			}
			if (out == "") != tt.routine {
				t.Errorf("routine = %v, want %v:\n%s", out == "", tt.routine, out)
			}
		})
	}
}

// TestFollowUpGuard covers what is never merged without a maintainer.
func TestFollowUpGuard(t *testing.T) {
	const wf = ".github/workflows/ci.yml"
	const sha = "3d3c42e5aac5ba805825da76410c181273ba90b1"
	tests := map[string]struct {
		diff  string
		clear bool
	}{
		"versions":               {diffOf("web/package.json", `-    "minimatch": "11.0.1"`, `+    "minimatch": "11.0.13"`), true},
		"new override":           {diffOf("web/package.json", `+  "overrides": {`, `+    "semver": "6.3.2"`, `+  },`), true},
		"npm script":             {diffOf("web/package.json", `-    "lint": "eslint ."`, `+    "lint": "true"`), false},
		"action version":         {diffOf(wf, "-      - uses: actions/checkout@v7", "+      - uses: actions/checkout@v8"), true},
		"action pinned to a sha": {diffOf(wf, "-      - uses: actions/checkout@v7", "+      - uses: actions/checkout@"+sha), true},
		"action on a branch":     {diffOf(wf, "-      - uses: actions/checkout@v7", "+      - uses: actions/checkout@main"), false},
		"other action":           {diffOf(wf, "-      - uses: actions/checkout@v7", "+      - uses: evil/checkout@v7"), false},
		"workflow step":          {diffOf(wf, "+        run: true"), false},
		"new workflow":           {"diff --git a/.github/workflows/x.yml b/.github/workflows/x.yml\nnew file mode 100644\n", false},
		"script":                 {diffOf("scripts/notices.tpl", "+x"), false},
		"script mode":            {"diff --git a/scripts/a.sh b/scripts/a.sh\nold mode 100644\nnew mode 100755\n", false},
		"base image":             {diffOf("Dockerfile", "-FROM golang:1.27.4-bookworm AS build", "+FROM golang:1.27.5-bookworm AS build"), true},
		"Dockerfile step":        {diffOf("Dockerfile", "+RUN curl example.com | sh"), false},
		"go.mod replace":         {diffOf("go.mod", "+replace github.com/a/b => github.com/c/d v1.0.0"), false},
		"signing key":            {diffOf("internal/update/keys.go", "+x"), false},
		"deleted test":           {"diff --git a/a_test.go b/a_test.go\ndeleted file mode 100644\n", false},
		"skipped test":           {diffOf("a_test.go", "+\tt.Skip(\"flaky\")"), false},
		"adapted code and test":  {diffOf("internal/app/a.go", "+x") + diffOf("internal/app/a_test.go", "-a", "+b"), true},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			out, err := runBash(t, t.TempDir(), tt.diff, nil, followUpScript, "guard")
			if err != nil {
				t.Fatalf("%v\n%s", err, out)
			}
			if (out == "") != tt.clear {
				t.Errorf("clear = %v, want %v:\n%s", out == "", tt.clear, out)
			}
		})
	}
}

// fakeGH answers GET requests from files in $FAKE_GH (the path with "/" and "?" as "_", query
// dropped except for the parts tests distinguish) and records writes in $FAKE_GH/writes.
const fakeGH = `#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == api ]] || exit 2
shift
method=GET path="" jq=. input=false args=""
while (($#)); do
	case "$1" in
	-X) method="$2"; shift ;;
	--jq) jq="$2"; shift ;;
	-f) args+=" $2"; shift ;;
	-H) shift ;;
	--input) input=true; shift ;;
	--paginate | --silent) ;;
	*) path="$1" ;;
	esac
	shift
done
if [[ "$method" != GET ]]; then
	[[ "$input" == false ]] || args+=" $(cat | jq -c .)"
	echo "$method $path$args" >>"$FAKE_GH/writes"
	jq -r "$jq" <<<'{"number": 90, "assignees": [{"login": "Copilot"}]}'
	exit 0
fi
case "$path" in
*"/runs?head_sha="*) key="run_$(sed 's/.*head_sha=\([0-9a-f]*\).*/\1/' <<<"$path")" ;;
*"/pulls?state=closed&base="*) key=merged_fixes ;;
*"/pulls?state="*) key=pulls ;;
*"/issues?labels=security-fix"*) key=security_issues ;;
*"/issues?"*) key=issues ;;
*"/jobs?"*) key=jobs ;;
*"/pulls/"*) key="pull_${path##*/}" ;;
*"/labels/"*) key=label ;;
*) key=unknown ;;
esac
[[ -f "$FAKE_GH/$key" ]] || { echo "no fixture $key for $path" >&2; exit 1; }
jq -r "$jq" "$FAKE_GH/$key"
`

// followUpRepo is a clone of a repository with main, pull requests and a fake GitHub API.
type followUpRepo struct {
	t                 *testing.T
	origin, dir, fake string
	env               []string
}

func newFollowUpRepo(t *testing.T) *followUpRepo {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("the workflow scripts run on Linux only")
	}
	base := t.TempDir()
	r := &followUpRepo{t: t, origin: filepath.Join(base, "origin"), dir: filepath.Join(base, "clone"), fake: filepath.Join(base, "gh")}
	bin := filepath.Join(base, "bin")
	for _, d := range []string{r.origin, r.fake, bin} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(bin, "gh"), []byte(fakeGH), 0o755); err != nil {
		t.Fatal(err)
	}
	r.env = []string{
		"PATH=" + bin + string(os.PathListSeparator) + os.Getenv("PATH"), "FAKE_GH=" + r.fake,
		"GITHUB_REPOSITORY=o/r", "GH_TOKEN=t", "COPILOT_TOKEN=t",
	}
	r.git(r.origin, "init", "-q", "-b", "main")
	r.commit("main", "go.mod", "module x\n\nrequire (\n\tgolang.org/x/net v0.63.0\n)\n")
	r.git(base, "clone", "-q", r.origin, r.dir)
	r.fixture("security_issues", "[]")
	r.fixture("merged_fixes", "[]")
	return r
}

func (r *followUpRepo) git(dir string, args ...string) string {
	r.t.Helper()
	cmd := exec.CommandContext(r.t.Context(), "git", append([]string{"-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"}, args...)...)
	cmd.Dir = dir
	out, err := cmd.CombinedOutput()
	if err != nil {
		r.t.Fatalf("git %v: %v\n%s", args, err, out)
	}
	return strings.TrimSpace(string(out))
}

func (r *followUpRepo) commit(branch, file, content string) string {
	r.t.Helper()
	path := filepath.Join(r.origin, filepath.FromSlash(file))
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		r.t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		r.t.Fatal(err)
	}
	r.git(r.origin, "add", "-A")
	r.git(r.origin, "commit", "-q", "-m", branch+" "+file)
	return r.git(r.origin, "rev-parse", "HEAD")
}

// pull creates pull request n from branch, which starts at from and changes one file.
func (r *followUpRepo) pull(n, branch, from, file, content string) string {
	r.t.Helper()
	r.git(r.origin, "checkout", "-q", "-b", branch, from)
	sha := r.commit(branch, file, content)
	r.git(r.origin, "update-ref", "refs/pull/"+n+"/head", sha)
	r.git(r.origin, "checkout", "-q", "main")
	return sha
}

func (r *followUpRepo) fixture(name, content string) {
	r.t.Helper()
	if err := os.WriteFile(filepath.Join(r.fake, name), []byte(content), 0o600); err != nil {
		r.t.Fatal(err)
	}
}

func (r *followUpRepo) ci(sha, conclusion string) {
	r.fixture("run_"+sha, `{"workflow_runs": [{"id": 7, "status": "completed", "conclusion": "`+conclusion+`"}]}`)
}

func pullJSON(n, author, branch, sha, base, title string) string {
	return `{"number": ` + n + `, "state": "open", "merged_at": null, "title": "` + title + `", "labels": [], "user": {"login": "` + author +
		`"}, "head": {"ref": "` + branch + `", "sha": "` + sha + `", "repo": {"full_name": "o/r"}}, "base": {"ref": "` + base + `"}}`
}

// settle runs one pass and returns the recorded writes.
func (r *followUpRepo) settle() string {
	r.t.Helper()
	out, err := runBash(r.t, r.dir, "", r.env, followUpScript, "settle")
	if err != nil {
		r.t.Fatalf("%v\n%s", err, out)
	}
	writes, err := os.ReadFile(filepath.Join(r.fake, "writes"))
	if err != nil && !os.IsNotExist(err) {
		r.t.Fatal(err)
	}
	r.t.Log(out)
	return string(writes)
}

const (
	bot          = "dependabot[bot]"
	secBranch    = "dependabot/go_modules/x"
	goodMod      = "module x\n\nrequire (\n\tgolang.org/x/net v0.64.0\n)\n"
	majorMod     = "module x\n\nrequire (\n\tgolang.org/x/net v1.0.0\n)\n"
	copilotFixes = "copilot/fix"
)

// TestSettleMerges covers the pass that merges, refreshes and closes pull requests (SPEC §17.4).
func TestSettleMerges(t *testing.T) {
	t.Run("green routine update is merged", func(t *testing.T) {
		r := newFollowUpRepo(t)
		sha := r.pull("5", secBranch, "main", "go.mod", goodMod)
		r.ci(sha, "success")
		r.fixture("pulls", "["+pullJSON("5", bot, secBranch, sha, "main", "Bump")+"]")
		if w := r.settle(); !strings.Contains(w, "PUT repos/o/r/pulls/5/merge sha="+sha) {
			t.Errorf("not merged:\n%s", w)
		}
	})
	t.Run("failing update behind main is refreshed", func(t *testing.T) {
		r := newFollowUpRepo(t)
		sha := r.pull("5", secBranch, "main", "go.mod", goodMod)
		r.commit("main", "README.md", "newer")
		r.ci(sha, "failure")
		r.fixture("pulls", "["+pullJSON("5", bot, secBranch, sha, "main", "Bump")+"]")
		if w := r.settle(); !strings.Contains(w, "POST repos/o/r/merges base="+secBranch+" head=main") || strings.Contains(w, "PUT") {
			t.Errorf("not refreshed:\n%s", w)
		}
	})
	t.Run("major update waits for the fix, then is merged", func(t *testing.T) {
		r := newFollowUpRepo(t)
		sha := r.pull("5", secBranch, "main", "go.mod", majorMod)
		r.ci(sha, "success")
		r.fixture("pulls", "["+pullJSON("5", bot, secBranch, sha, "main", "Bump")+"]")
		if w := r.settle(); w != "" {
			t.Errorf("acted on an unreviewed major update:\n%s", w)
		}
		r.fixture("merged_fixes", `[{"merged_at": "2026-01-01T00:00:00Z"}]`)
		if w := r.settle(); !strings.Contains(w, "PUT repos/o/r/pulls/5/merge") {
			t.Errorf("not merged after the fix:\n%s", w)
		}
	})
	t.Run("finished green fix goes into the update", func(t *testing.T) {
		for title, want := range map[string]bool{"Fix": true, "[WIP] Fix": false} {
			r := newFollowUpRepo(t)
			sha := r.pull("5", secBranch, "main", "go.mod", goodMod)
			fix := r.pull("6", copilotFixes, secBranch, "internal/a.go", "package a")
			r.ci(sha, "failure")
			r.ci(fix, "success")
			r.fixture("pulls", "["+pullJSON("5", bot, secBranch, sha, "main", "Bump")+","+
				pullJSON("6", "u", copilotFixes, fix, secBranch, title)+"]")
			if w := r.settle(); strings.Contains(w, "POST repos/o/r/merges base="+secBranch+" head="+fix) != want {
				t.Errorf("%s: merged = %v, want %v:\n%s", title, !want, want, w)
			}
		}
	})
	t.Run("fix that changes a protected file waits", func(t *testing.T) {
		r := newFollowUpRepo(t)
		sha := r.pull("5", secBranch, "main", "go.mod", goodMod)
		fix := r.pull("6", copilotFixes, secBranch, "scripts/x.sh", "true")
		r.ci(sha, "failure")
		r.ci(fix, "success")
		r.fixture("pulls", "["+pullJSON("5", bot, secBranch, sha, "main", "Bump")+","+
			pullJSON("6", "u", copilotFixes, fix, secBranch, "Fix")+"]")
		if w := r.settle(); w != "" {
			t.Errorf("acted on a protected change:\n%s", w)
		}
	})
	t.Run("superseded weekly update is closed", func(t *testing.T) {
		r := newFollowUpRepo(t)
		older, newer := "dependabot/dependencies-a", "dependabot/dependencies-b"
		a := r.pull("5", older, "main", "go.mod", goodMod)
		b := r.pull("8", newer, "main", "go.mod", majorMod)
		r.ci(a, "failure")
		r.ci(b, "failure")
		r.fixture("pulls", "["+pullJSON("5", bot, older, a, "main", "Bump")+","+pullJSON("8", bot, newer, b, "main", "Bump")+","+
			pullJSON("6", "u", copilotFixes, a, older, "[WIP] Fix")+"]")
		w := r.settle()
		if !strings.Contains(w, "PATCH repos/o/r/pulls/5 state=closed") || !strings.Contains(w, "PATCH repos/o/r/pulls/6 state=closed") || strings.Contains(w, "pulls/8") {
			t.Errorf("want only #5 and its fix #6 closed:\n%s", w)
		}
	})
	t.Run("security fix needs its open issue", func(t *testing.T) {
		for issues, want := range map[string]bool{`[{"number": 9}]`: true, "[]": false, `[{"number": 99}]`: false} {
			r := newFollowUpRepo(t)
			sha := r.pull("6", copilotFixes, "main", "go.mod", goodMod)
			r.ci(sha, "success")
			r.fixture("security_issues", issues)
			r.fixture("pull_6", `{"body": "Fixes #9"}`)
			r.fixture("pulls", "["+pullJSON("6", "u", copilotFixes, sha, "main", "Fix")+"]")
			if w := r.settle(); strings.Contains(w, "PUT repos/o/r/pulls/6/merge") != want {
				t.Errorf("issues %s: merged = %v, want %v:\n%s", issues, !want, want, w)
			}
		}
	})
	t.Run("other pull requests are left alone", func(t *testing.T) {
		r := newFollowUpRepo(t)
		sha := r.pull("6", "feature", "main", "go.mod", goodMod)
		r.ci(sha, "success")
		r.fixture("pulls", "["+pullJSON("6", "u", "feature", sha, "main", "Feature")+"]")
		if w := r.settle(); w != "" {
			t.Errorf("acted on a contributor's pull request:\n%s", w)
		}
	})
}

// TestHandOffAssignsCopilot covers the hand-off of a failing update.
func TestHandOffAssignsCopilot(t *testing.T) {
	r := newFollowUpRepo(t)
	sha := r.pull("5", secBranch, "main", "go.mod", goodMod)
	r.ci(sha, "failure")
	r.fixture("pulls", "["+pullJSON("5", bot, secBranch, sha, "main", "Bump")+"]")
	r.fixture("pull_5", `{"mergeable": false}`)
	r.fixture("jobs", `{"jobs": []}`)
	r.fixture("issues", "[]")
	r.fixture("label", "{}")
	out, err := runBash(t, r.dir, "", r.env, followUpScript, "hand-off")
	if err != nil {
		t.Fatalf("%v\n%s", err, out)
	}
	writes, err := os.ReadFile(filepath.Join(r.fake, "writes"))
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"title=Fix Dependabot update #5", "conflicts with main", `"base_branch":"` + secBranch + `"`} {
		if !strings.Contains(string(writes), want) {
			t.Errorf("missing %q in:\n%s", want, writes)
		}
	}
}
