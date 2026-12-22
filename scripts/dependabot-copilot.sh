#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Dependency and security follow-up for the dependabot-copilot and security workflows (SPEC
# §17.4). Every command works on $GITHUB_REPOSITORY; diffs come from the clone in the current
# directory (full history, remote origin).
#
#   scripts/dependabot-copilot.sh follow-up < <unified diff>
#       Prints one line per reason why a dependency update needs more than its own version
#       changes (and so a spec update or a code change), nothing for a routine update. Routine:
#       only go.mod require lines, go.sum, web/package.json, web/package-lock.json and
#       THIRD_PARTY_NOTICES.md change, with no major version step in go.mod or web/package.json
#       (for 0.x versions the second number counts, except for golang.org/x modules) and no
#       change of the go or toolchain directive.
#
#   scripts/dependabot-copilot.sh guard < <unified diff>
#       Prints one line per change that is never merged automatically: workflows and other
#       .github files (except the version of a "uses:" line), scripts, build and lint
#       configuration, deployment files, licences, signing keys, VERSION, npm scripts, Dockerfile
#       steps, go.mod replacements, and deleted or skipped tests. A maintainer releases such a pull request with the label ready-to-apply.
#
#   scripts/dependabot-copilot.sh notices <dir>
#       Runs `make notices` on every open Dependabot branch and writes the changed file and the
#       branch head to <dir>/<pr>/. Runs dependency tooling, so it gets no write credentials.
#
#   scripts/dependabot-copilot.sh push-notices <dir>
#       Commits those files to their branches through the API, unless a branch has moved.
#
#   scripts/dependabot-copilot.sh settle
#       One pass over the open pull requests, needs COPILOT_TOKEN for writes so they start ci:
#       closes superseded Dependabot pull requests, merges finished green agent fixes into their
#       Dependabot branch, brings failing branches up to date with main, and merges green
#       Dependabot pull requests and green security fixes into main.
#
#   scripts/dependabot-copilot.sh hand-off
#       For every open Dependabot pull request whose ci run failed, that conflicts with main, or
#       whose update is not routine, opens one issue (label dependabot-fix) with the failed jobs'
#       annotations and assigns it to the Copilot coding agent, working on the Dependabot
#       branch. Closes dependabot-fix issues whose pull request is closed.
#
#   scripts/dependabot-copilot.sh security-issue <run id>
#       Opens one issue (label security-fix) for a failed security run and assigns it to Copilot,
#       which opens a pull request into main. Nothing while such an issue is open.
#
#   scripts/dependabot-copilot.sh security-clear
#       Closes the open security-fix issues after a clean scan.
#
# GH_TOKEN reads and writes issues; COPILOT_TOKEN is a user token that may assign Copilot, push
# and merge (the API does not accept installation tokens for Copilot, and what GITHUB_TOKEN
# pushes or merges starts no workflows).
# shellcheck disable=SC2016 # backticks in printf formats are Markdown code spans, not expansions
set -euo pipefail

readonly label="dependabot-fix"
readonly ci_workflow="ci.yml"
readonly copilot_login="copilot-swe-agent[bot]"
readonly title_prefix="Fix Dependabot update #"
readonly max_annotations_per_job=15
readonly max_annotation_chars=1500
readonly max_body_chars=60000
readonly security_label="security-fix"
readonly ready_label="ready-to-apply"
readonly wip_prefix="[WIP]"
readonly weekly_branch="dependabot/dependencies-"
readonly security_title="Fix the findings of the security scan"
readonly exit_too_new=3 # of update-age.mjs

follow_up() {
	awk '
	function major(name, v,   n) {
		sub(/^[^0-9]*/, "", v)
		n = split(v, p, ".")
		if (n == 0 || p[1] == "") return ""
		return (p[1] == "0" && n > 1 && name !~ /^go\.mod golang\.org\/x\//) ? "0." p[2] : p[1]
	}
	function note(name, sign, ver) {
		if (sign == "-") old[name] = ver; else new[name] = ver
	}
	/^diff --git / { file = $4; sub(/^b\//, "", file); files[file] = 1; next }
	/^(---|\+\+\+) / { next }
	file == "go.mod" && /^[-+](go|toolchain) / {
		print "go.mod: " substr($0, 2) " (the Go release is pinned in SPEC §5)"; next
	}
	file == "go.mod" && /^[-+]\t?(require )?[a-z0-9][^ \t]* v[0-9]/ {
		line = substr($0, 2); sub(/^\t/, "", line); sub(/^require /, "", line)
		split(line, f, /[ \t]+/); note("go.mod " f[1], substr($0, 1, 1), f[2]); next
	}
	file == "web/package.json" && /^[-+][ \t]*"[^"]+":[ \t]*"[~^]?[0-9]/ {
		line = substr($0, 2); gsub(/[",]/, "", line); sub(/^[ \t]*/, "", line)
		split(line, f, /:[ \t]*/); note("web/package.json " f[1], substr($0, 1, 1), f[2]); next
	}
	END {
		routine["go.mod"]; routine["go.sum"]; routine["web/package.json"]
		routine["web/package-lock.json"]; routine["THIRD_PARTY_NOTICES.md"]
		for (x in files) if (!(x in routine)) print x ": not a routine dependency file (check SPEC.md for the versions it pins)"
		for (k in new) if ((k in old) && major(k, old[k]) != major(k, new[k]))
			print k ": major update " old[k] " -> " new[k] " (needs a deliberate review)"
	}' | sort
}

guard() {
	awk '
	function protected(f) {
		return f ~ /^(\.github|scripts|deploy)\// ||
			f ~ /^(LICENSE|LICENSING\.md|NOTICE|SECURITY\.md|VERSION|Makefile|build\.ps1|\.golangci\.yml|\.gitattributes)$/ ||
			f ~ /^web\/(scripts\/|\.npmrc|eslint\.config|tsconfig|vite\.config|vitest\.config|playwright\.config)/ ||
			f == "internal/update/keys.go"
	}
	function is_test(f) { return f ~ /_test\.go$|\.(test|spec)\.[jt]sx?$/ }
	/^diff --git / {
		file = $3; sub(/^a\//, "", file); hunk = 0
		workflow = file ~ /^\.github\/workflows\//
		if (protected(file) && !workflow) changed[file] = 1
		next
	}
	!hunk && /^(deleted file|new file|old mode|Binary files|GIT binary)/ {
		if (workflow) changed[file] = 1
		if (is_test(file) && /^deleted/) print file ": a test is deleted"
		next
	}
	/^@@/ { hunk = 1; next }
	!hunk || !/^[-+]/ { next }
	{ line = substr($0, 2) }
	workflow {
		if (line ~ /^[ \t]*(- )?uses:[ \t]*[A-Za-z0-9_.\/-]+@(v?[0-9][0-9.]*|[0-9a-f]{40})[ \t]*(#.*)?$/) {
			action = line; sub(/^[ \t]*(- )?uses:[ \t]*/, "", action); sub(/@.*/, "", action)
			uses[file " " action] += (/^\+/) ? 1 : -1
		} else changed[file] = 1
		next
	}
	file == "web/package.json" && line !~ /^[ \t]*"[@A-Za-z0-9_.\/-]+":[ \t]*"[~^]?[0-9][0-9A-Za-z.+-]*",?$/ &&
		line !~ /^[ \t]*("overrides":[ \t]*\{|\},?)?$/ { print file ": more than versions change" }
	file == "Dockerfile" && line !~ /^(FROM |#|$)/ { print file ": more than base images change" }
	file == "go.mod" && line ~ /^[ \t]*(replace|exclude)|=>/ { print file ": a replace or exclude directive changes" }
	is_test(file) && /^\+.*(t\.Skip|testing\.Short|\.(skip|todo|only)\()/ { print file ": a test is skipped" }
	END {
		for (f in changed) print f ": protected file"
		for (u in uses) if (uses[u] != 0) { split(u, p, " "); print p[1] ": the actions it uses change" }
	}' | sort -u
}

update_diff() { # <head sha>: its change since it left main
	local base
	base="$(git merge-base origin/main "$1")" || return 1
	git -c core.quotePath=false diff --no-renames --no-ext-diff "$base" "$1"
}

fetch_pull() { # <pr>: makes its head available
	git fetch -q --no-tags origin "+refs/pull/$1/head:refs/remotes/pull/$1"
}

ci_state() { # <repo> <sha> → "<run id> <status> <conclusion>" of the newest pull-request ci run
	gh api "repos/$1/actions/workflows/$ci_workflow/runs?head_sha=$2&event=pull_request&per_page=1" \
		--jq '.workflow_runs[0] // {} | "\(.id // "-") \(.status // "none") \(.conclusion // "-")"'
}

failed_jobs() { # <repo> <run id> → markdown list of failed jobs with their annotations
	local repo="$1" run="$2" id name
	while IFS=$'\t' read -r id name; do
		[[ -n "$id" ]] || continue
		printf -- '- **%s**\n' "$name"
		gh api "repos/$repo/check-runs/$id/annotations?per_page=$max_annotations_per_job" \
			--jq ".[] | \"  - \(.title // \"annotation\"): \(.message | .[0:$max_annotation_chars] | gsub(\"\\n\"; \"\\n    \"))\""
	done < <(gh api "repos/$repo/actions/runs/$run/jobs?per_page=100" \
		--jq '.jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out") | "\(.id)\t\(.name)"')
}

issue_body() { # <repo> <pr> <branch> <sha> <run id> <conclusion> <reasons, one per line>
	local repo="$1" pr="$2" branch="$3" sha="$4" run="$5" conclusion="$6" reasons="$7"
	{
		printf 'Dependabot pull request #%s (branch `%s`, head `%s`) cannot be applied as it is.\n\n' \
			"$pr" "$branch" "$sha"
		if [[ "$conclusion" != success ]]; then
			printf '### ci failed\n\n[ci run](https://github.com/%s/actions/runs/%s) concluded `%s`. Failed jobs and their annotations:\n\n' \
				"$repo" "$run" "$conclusion"
			failed_jobs "$repo" "$run"
			printf '\n'
		fi
		if [[ -n "$reasons" ]]; then
			printf '### Not a routine update\n\n'
			printf -- '- %s\n' "${reasons//$'\n'/$'\n'- }"
			printf '\n'
		fi
		printf '### Task\n\n'
		printf 'Work on top of the Dependabot branch `%s` and open a pull request into it, following ' "$branch"
		printf '`.github/copilot-instructions.md`. Keep the versions Dependabot proposes; make ci green and '
		printf 'update SPEC.md where it pins a changed version. If an update cannot be made to work, say so in '
		printf 'the pull request instead of weakening a check.\n'
	} >"$work/body"
	head -c "$max_body_chars" "$work/body"
}

assign_copilot() { # <repo> <issue> <base branch> <instructions>
	local assigned
	assigned="$(jq -n --arg login "$copilot_login" --arg repo "$1" --arg branch "$3" --arg instructions "$4" \
		'{assignees: [$login], agent_assignment: {target_repo: $repo, base_branch: $branch, custom_instructions: $instructions}}' |
		GH_TOKEN="$COPILOT_TOKEN" gh api -X POST "repos/$1/issues/$2/assignees" --input - \
			--jq '[.assignees[].login | select(test("copilot"; "i"))] | length')"
	if [[ "$assigned" -eq 0 ]]; then
		echo "::error title=dependabot-copilot::Copilot was not assigned to issue #$2 (is the coding agent enabled for this repository?)"
		return 1
	fi
}

hand_off_one() { # <repo> <pr> <branch> <sha> <existing titles>
	local repo="$1" pr="$2" branch="$3" sha="$4" existing="$5" state run status conclusion reasons body issue
	if grep -qxF "$title_prefix$pr" <<<"$existing"; then
		echo "#$pr: already handed off"
		return
	fi
	state="$(ci_state "$repo" "$sha")"
	read -r run status conclusion <<<"$state"
	if [[ "$status" != completed || "$conclusion" == cancelled ]]; then
		echo "#$pr: ci not finished ($status $conclusion)"
		return
	fi
	fetch_pull "$pr"
	reasons="$(update_diff "$sha" | follow_up)"
	if [[ "$(gh api "repos/$repo/pulls/$pr" --jq .mergeable)" == false ]]; then
		reasons="conflicts with main: merge main into the branch and resolve them, keeping the newer versions${reasons:+$'\n'$reasons}"
	fi
	if [[ "$conclusion" == success && -z "$reasons" ]]; then
		echo "#$pr: green routine update, nothing to do"
		return
	fi
	body="$(issue_body "$repo" "$pr" "$branch" "$sha" "$run" "$conclusion" "$reasons")"
	issue="$(gh api -X POST "repos/$repo/issues" -f title="$title_prefix$pr" -f body="$body" \
		-f "labels[]=$label" --jq .number)"
	assign_copilot "$repo" "$issue" "$branch" "Fix Dependabot pull request #$pr as described in issue #$issue." || return 1
	echo "#$pr: handed to Copilot in issue #$issue"
}

close_finished() { # <repo>: close open dependabot-fix issues whose pull request is closed
	local repo="$1" issue title pr state
	while IFS=$'\t' read -r issue title; do
		pr="${title#"$title_prefix"}"
		[[ "$pr" =~ ^[0-9]+$ ]] || continue
		state="$(gh api "repos/$repo/pulls/$pr" --jq .state)"
		[[ "$state" == closed ]] || continue
		gh api -X POST "repos/$repo/issues/$issue/comments" \
			-f body="Dependabot pull request #$pr is closed, so this task is finished." >/dev/null
		gh api -X PATCH "repos/$repo/issues/$issue" -f state=closed >/dev/null
		echo "issue #$issue closed (#$pr is closed)"
	done < <(gh api --paginate "repos/$repo/issues?labels=$label&state=open&per_page=100" \
		--jq '.[] | select(.pull_request == null) | "\(.number)\t\(.title)"')
}

need_tokens() {
	: "${GITHUB_REPOSITORY:?}" "${GH_TOKEN:?}"
	[[ -n "${COPILOT_TOKEN:-}" ]] && return
	echo "::error title=dependabot-copilot::secret COPILOT_ASSIGN_TOKEN is not set, so updates can neither be merged nor handed to Copilot"
	exit 1
}

ensure_label() { # <repo> <label> <description>
	gh api "repos/$1/labels/$2" >/dev/null 2>&1 ||
		gh api -X POST "repos/$1/labels" -f name="$2" -f color=0e8a16 -f description="$3" >/dev/null
}

open_pulls() { # <repo>: number, author, head branch, head repo, head sha, base, labels ("-" for none), title
	gh api --paginate "repos/$1/pulls?state=open&per_page=100" --jq '.[] |
		[.number, .user.login, .head.ref, (.head.repo.full_name // "-"), .head.sha, .base.ref,
		 ([.labels[].name] | join(",") | if . == "" then "-" else . end),
		 (.title | gsub("[\t\n]"; " "))] | @tsv'
}

notices() { # <dir>
	: "${GITHUB_REPOSITORY:?}" "${GH_TOKEN:?}"
	local repo="$GITHUB_REPOSITORY" out="$1" start pr author branch head_repo sha base labels title
	start="$(git rev-parse HEAD)"
	mkdir -p "$out"
	open_pulls "$repo" >"$work/pulls"
	while IFS=$'\t' read -r pr author branch head_repo sha base labels title; do
		[[ "$author" == "dependabot[bot]" && "$head_repo" == "$repo" && "$base" == main ]] || continue
		fetch_pull "$pr"
		git checkout -q --force --detach "$sha"
		if ! env -u GH_TOKEN make notices </dev/null; then
			echo "::warning title=dependabot-copilot::make notices failed on #$pr; left to ci and the hand-off"
		elif git diff --quiet -- THIRD_PARTY_NOTICES.md; then
			echo "#$pr: THIRD_PARTY_NOTICES.md is up to date"
		else
			mkdir -p "$out/$pr"
			cp THIRD_PARTY_NOTICES.md "$out/$pr/"
			printf '%s\n' "$sha" >"$out/$pr/sha"
			printf '%s\n' "$branch" >"$out/$pr/branch"
			echo "#$pr: THIRD_PARTY_NOTICES.md regenerated"
		fi
		git checkout -q --force --detach "$start"
	done <"$work/pulls"
}

push_notices() { # <dir>
	need_tokens
	local repo="$GITHUB_REPOSITORY" dir pr sha branch blob
	for dir in "$1"/*/; do
		[[ -f "$dir/sha" ]] || continue
		pr="$(basename "$dir")"
		sha="$(cat "$dir/sha")"
		branch="$(cat "$dir/branch")"
		# The files come from a job that ran dependency tooling, so nothing in them is trusted
		# beyond the text of the notices: the branch must be this pull request's Dependabot branch.
		if [[ ! "$pr" =~ ^[0-9]+$ || "$(gh api "repos/$repo/pulls/$pr" --jq '"\(.user.login) \(.head.ref) \(.head.sha)"')" != "dependabot[bot] $branch $sha" ]]; then
			echo "#$pr: the branch moved, next run"
			continue
		fi
		blob="$(gh api "repos/$repo/contents/THIRD_PARTY_NOTICES.md?ref=$sha" --jq .sha)"
		jq -n --rawfile text "$dir/THIRD_PARTY_NOTICES.md" --arg branch "$branch" --arg sha "$blob" \
			'{message: "deps: regenerate THIRD_PARTY_NOTICES.md", content: ($text | @base64), branch: $branch, sha: $sha}' |
			GH_TOKEN="$COPILOT_TOKEN" gh api -X PUT "repos/$repo/contents/THIRD_PARTY_NOTICES.md" --input - >/dev/null
		echo "#$pr: THIRD_PARTY_NOTICES.md pushed"
	done
}

green() { # <repo> <sha>: its newest pull-request ci run passed
	local run status conclusion
	read -r run status conclusion <<<"$(ci_state "$1" "$2")"
	[[ "$conclusion" != action_required ]] ||
		echo "::warning title=dependabot-copilot::ci run $run waits for approval; allow workflow runs for Copilot in the repository's Copilot settings" >&2
	[[ "$status" == completed && "$conclusion" == success ]]
}

may_merge() { # <pr> <sha> <labels>: no protected change, or released by a maintainer; prints why not
	local reasons
	[[ ",$3," != *",$ready_label,"* ]] || return 0
	reasons="$(update_diff "$2" | guard)" || return 1 # never merge what could not be checked
	[[ -n "$reasons" ]] || return 0
	echo "::warning title=dependabot-copilot::#$1 is green but needs a review and the label $ready_label: ${reasons//$'\n'/; }"
	return 1
}

merge_pull() { # <repo> <pr> <sha>
	if GH_TOKEN="$COPILOT_TOKEN" gh api -X PUT "repos/$1/pulls/$2/merge" -f sha="$3" -f merge_method=merge >/dev/null; then
		echo "#$2: merged"
	else
		echo "::error title=dependabot-copilot::#$2 is green but could not be merged (a workflow change needs the Workflows permission of COPILOT_ASSIGN_TOKEN)"
		return 1
	fi
}

close_superseded() { # <repo> <pr> <branch>; the weekly update replaces the earlier one
	[[ "$3" == "$weekly_branch"* ]] || return 1
	local newer number base
	newer="$(gh api "repos/$1/pulls?state=all&base=main&per_page=100" --jq \
		"[.[] | select(.user.login == \"dependabot[bot]\" and .number > $2 and (.merged_at != null or .state == \"open\") and (.head.ref | startswith(\"$weekly_branch\"))) | .number] | max // empty")"
	[[ -n "$newer" ]] || return 1
	gh api -X POST "repos/$1/issues/$2/comments" -f body="Superseded by the newer weekly update #$newer." >/dev/null
	gh api -X PATCH "repos/$1/pulls/$2" -f state=closed >/dev/null
	echo "#$2: closed, superseded by #$newer"
	while IFS=$'\t' read -r number _ _ _ _ base _; do # and the agent's pull requests into it
		[[ "$base" == "$3" ]] || continue
		gh api -X PATCH "repos/$1/pulls/$number" -f state=closed >/dev/null
		echo "#$number: closed with #$2"
	done <"$work/pulls"
}

settle_fix() { # <repo> <dependabot branch>: merges the finished, green agent fix into it; fails when there is none
	local repo="$1" branch="$2" pr author head head_repo sha base labels title
	while IFS=$'\t' read -r pr author head head_repo sha base labels title; do
		[[ "$base" == "$branch" && "$head_repo" == "$repo" && "$head" == copilot/* && "$title" != "$wip_prefix"* ]] || continue
		green "$repo" "$sha" || continue
		fetch_pull "$pr" || return 1
		may_merge "$pr" "$sha" "$labels" || continue
		# A merge through the branch API also works for a draft, and GitHub marks the pull request merged.
		GH_TOKEN="$COPILOT_TOKEN" gh api -X POST "repos/$repo/merges" -f base="$branch" -f head="$sha" \
			-f commit_message="deps: merge the fix #$pr" >/dev/null || return 1
		echo "#$pr: fix merged into $branch"
		return 0
	done <"$work/pulls"
	return 1
}

settle_update() { # <repo> <pr> <branch> <sha> <labels>
	local repo="$1" pr="$2" branch="$3" sha="$4" labels="$5" rc age reasons
	close_superseded "$repo" "$pr" "$branch" && return
	settle_fix "$repo" "$branch" && return
	fetch_pull "$pr" || return 1
	if ! green "$repo" "$sha"; then
		if [[ "$(ci_state "$repo" "$sha")" == *" completed failure" ]] && ! git merge-base --is-ancestor origin/main "$sha"; then
			if GH_TOKEN="$COPILOT_TOKEN" gh api -X POST "repos/$repo/merges" -f base="$branch" -f head=main \
				-f commit_message="deps: merge main" >/dev/null 2>&1; then
				echo "#$pr: brought up to date with main"
			else
				echo "#$pr: conflicts with main, left to the hand-off"
			fi
		else
			echo "#$pr: ci is not green"
		fi
		return
	fi
	reasons="$(update_diff "$sha" | follow_up)" || return 1
	if [[ -n "$reasons" && ",$labels," != *",$ready_label,"* ]] &&
		[[ "$(gh api "repos/$repo/pulls?state=closed&base=$branch&per_page=100" --jq '[.[] | select(.merged_at != null)] | length')" == 0 ]]; then
		echo "#$pr: not routine, waits for the agent's fix"
		return
	fi
	may_merge "$pr" "$sha" "$labels" || return 0
	if [[ "$branch" == "$weekly_branch"* ]]; then # security updates are exempt (SPEC §15.9)
		age="$(node scripts/update-age.mjs "$(git merge-base origin/main "$sha")" "$sha" 2>&1)" && rc=0 || rc=$?
		if [[ "$rc" -eq "$exit_too_new" ]]; then
			echo "#$pr: waits for the 7-day rule: ${age//$'\n'/, }"
			return
		elif [[ "$rc" -ne 0 ]]; then
			echo "::error title=dependabot-copilot::#$pr: version age check failed: ${age//$'\n'/ }"
			return 1
		fi
	fi
	merge_pull "$repo" "$pr" "$sha"
}

settle_security() { # <repo> <pr> <sha> <labels>
	local body issue
	body="$(gh api "repos/$1/pulls/$2" --jq '.body // ""')"
	while read -r issue; do
		[[ -n "$issue" ]] || continue
		grep -Eq "#$issue([^0-9]|\$)" <<<"$body" || continue
		green "$1" "$3" || { echo "#$2: ci is not green"; return; }
		fetch_pull "$2" || return 1
		may_merge "$2" "$3" "$4" || return 0
		# The label tells the maintainers' tooling that the merge is a security fix.
		gh api -X POST "repos/$1/issues/$2/labels" -f "labels[]=$security_label" >/dev/null
		merge_pull "$1" "$2" "$3"
		return
	done <"$work/security"
	echo "#$2: not linked to an open $security_label issue, left alone"
}

security_issues() { # <repo>: numbers of the open security-fix issues
	gh api --paginate "repos/$1/issues?labels=$security_label&state=open&per_page=100" \
		--jq '.[] | select(.pull_request == null) | .number'
}

settle() {
	need_tokens
	local repo="$GITHUB_REPOSITORY" pr author branch head_repo sha base labels title failed=false
	open_pulls "$repo" >"$work/pulls"
	security_issues "$repo" >"$work/security"
	while IFS=$'\t' read -r pr author branch head_repo sha base labels title <&3; do
		[[ "$base" == main && "$head_repo" == "$repo" ]] || continue
		git fetch -q --no-tags origin +main:refs/remotes/origin/main
		if [[ "$author" == "dependabot[bot]" ]]; then
			settle_update "$repo" "$pr" "$branch" "$sha" "$labels" || failed=true
		elif [[ "$branch" == copilot/* && "$title" != "$wip_prefix"* ]]; then
			settle_security "$repo" "$pr" "$sha" "$labels" || failed=true
		fi
	done 3<"$work/pulls"
	[[ "$failed" == false ]]
}

security_issue() { # <run id>
	need_tokens
	local repo="$GITHUB_REPOSITORY" run="$1" issue
	if [[ -n "$(security_issues "$repo")" ]]; then
		echo "a $security_label issue is already open"
		return
	fi
	ensure_label "$repo" "$security_label" "Finding of the security scan handed to the Copilot coding agent"
	{
		printf 'The [security scan](https://github.com/%s/actions/runs/%s) of `main` failed. Failed jobs and their annotations:\n\n' "$repo" "$run"
		failed_jobs "$repo" "$run"
		printf '\n### Task\n\nFix every finding by upgrading, in one pull request into `main`, following the section '
		printf '"Security tasks" of `.github/copilot-instructions.md`. Say `Fixes #<this issue>` in the pull request.\n'
	} >"$work/body"
	issue="$(gh api -X POST "repos/$repo/issues" -f title="$security_title" \
		-f body="$(head -c "$max_body_chars" "$work/body")" -f "labels[]=$security_label" --jq .number)"
	assign_copilot "$repo" "$issue" main "Fix the security findings as described in issue #$issue."
	echo "security scan handed to Copilot in issue #$issue"
}

security_clear() {
	: "${GITHUB_REPOSITORY:?}" "${GH_TOKEN:?}"
	local issue
	while read -r issue; do
		[[ -n "$issue" ]] || continue
		gh api -X POST "repos/$GITHUB_REPOSITORY/issues/$issue/comments" -f body="The security scan of \`main\` is clean again." >/dev/null
		gh api -X PATCH "repos/$GITHUB_REPOSITORY/issues/$issue" -f state=closed >/dev/null
		echo "issue #$issue closed"
	done < <(security_issues "$GITHUB_REPOSITORY")
}

hand_off() {
	need_tokens
	local repo="$GITHUB_REPOSITORY" existing pr branch sha
	ensure_label "$repo" "$label" "Dependabot update handed to the Copilot coding agent"
	existing="$(gh api --paginate "repos/$repo/issues?labels=$label&state=all&per_page=100" \
		--jq '.[] | select(.pull_request == null) | .title')"
	while IFS=$'\t' read -r pr branch sha; do
		[[ -n "$pr" ]] && hand_off_one "$repo" "$pr" "$branch" "$sha" "$existing"
	done < <(gh api --paginate "repos/$repo/pulls?state=open&base=main&per_page=100" \
		--jq '.[] | select(.user.login == "dependabot[bot]") | "\(.number)\t\(.head.ref)\t\(.head.sha)"')
	close_finished "$repo"
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

case "${1:-}" in
follow-up) follow_up ;;
guard) guard ;;
notices) notices "${2:?directory}" ;;
push-notices) push_notices "${2:?directory}" ;;
settle) settle ;;
hand-off) hand_off ;;
security-issue) security_issue "${2:?run id}" ;;
security-clear) security_clear ;;
*)
	sed -n '4,55p' "$0" | sed 's/^# \{0,1\}//' >&2
	exit 2
	;;
esac
