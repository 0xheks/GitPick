#!/bin/bash
set -euo pipefail
umask 077
cli="$1"
[[ "$cli" == /* ]] || cli="$PWD/$cli"
[[ -x "$cli" ]] || { echo "找不到 gitpick 可执行文件" >&2; exit 1; }
tmp="$(mktemp -d /private/tmp/GitPick-cli.XXXXXXXX)"
trap '/bin/rm -rf -- "$tmp"' EXIT
file="$tmp/accounts.json"
repo="$tmp/one"
other="$tmp/two"
linked="$tmp/linked"

# Drop inherited Git environment overrides. Only use disposable repositories and a private library.
isolated() {
    /usr/bin/env -i PATH=/usr/bin:/bin HOME="$tmp" TMPDIR="$tmp" XDG_CONFIG_HOME="$tmp" \
        GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 \
        GITPICK_LIBRARY="$file" "$@"
}
test_git() { isolated /usr/bin/git "$@"; }
gitpick() { isolated "$cli" "$@"; }
reject() {
    if gitpick "$@" >"$tmp/unexpected" 2>&1; then
        echo "此命令应被拒绝  gitpick $*" >&2
        exit 1
    fi
}

for root in "$repo" "$other"; do
    test_git init -q -b main "$root"
    test_git -C "$root" remote add origin "https://git.cli.test:9443/team/example.git"
done
mkdir "$repo/sub"
work="DB3F8B11-1E4C-42D5-9B6D-4E7017040011"
person="DB3F8B11-1E4C-42D5-9B6D-4E7017040022"
cat > "$file" <<JSON
{
    "accounts": [
        {"id":"$work","label":"公司","name":"Work","email":"work@example.test","host":"git.cli.test:9443","method":"https","httpsUser":"work","sshKey":""},
        {"id":"$person","label":"个人 账号","name":"Home","email":"home@example.test","host":"git.cli.test:9443","method":"https","httpsUser":"home","sshKey":""},
        {"id":"DB3F8B11-1E4C-42D5-9B6D-4E7017040033","label":"公司","name":"Else","email":"other@example.test","host":"git.cli.test:8443","method":"https","httpsUser":"else","sshKey":""}
    ],
    "lastFolder":"file://$other/"
}
JSON
cp "$file" "$tmp/before.json"
cp "$other/.git/config" "$tmp/other.config"
cd "$tmp"
gitpick list | grep -Fq "$work"
reject status
reject use "$work"
cd "$repo/sub"
gitpick status | grep -Fq "$repo"
gitpick history | grep -Fq "暂无"
reject use 公司
reject bind 不存在
reject preferred
reject undo
reject use "$person" extra
reject use DB3F8B11-1E4C-42D5-9B6D-4E7017040033
cmp "$tmp/before.json" "$file"

gitpick bind "$work" > /dev/null
[[ "$(test_git config --local user.email)" == work@example.test ]]
gitpick use "个人 账号" > /dev/null
[[ "$(test_git config --local user.name)" == Home ]]
[[ "$(test_git config --local credential.https://git.cli.test:9443.username)" == home ]]
gitpick | grep -Fq "常用  公司"
gitpick status | grep -Fq "当前  个人 账号"
gitpick history | grep -Fq "切换当前账号"
gitpick preferred > /dev/null
[[ "$(test_git config --local user.name)" == Work ]]
gitpick undo > /dev/null
[[ "$(test_git config --local user.name)" == Home ]]
test_git config user.name External
reject undo
[[ "$(test_git config --local user.name)" == External ]]

test_git commit -q --allow-empty -m fixture
test_git worktree add --quiet --detach "$linked"
reject preferred
grep -Fq -- "--allow-shared" "$tmp/unexpected"
cd "$linked"
gitpick preferred --allow-shared > /dev/null
[[ "$(test_git -C "$repo" config --local user.name)" == Work ]]
[[ "$(test_git config --local user.name)" == Work ]]
cmp "$tmp/other.config" "$other/.git/config"
echo "gitpick 命令行测试通过"
