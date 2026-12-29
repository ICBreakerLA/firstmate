set -eu
prefix="$RUNNER_TEMP/fm-ci-tools/npm"
# Point npm's global prefix at the cached tree for the rest of the job,
# so `npm root -g` and every PATH lookup agree on where they live.
export NPM_CONFIG_PREFIX="$prefix"
echo "NPM_CONFIG_PREFIX=$prefix" >> "$GITHUB_ENV"
echo "$prefix/bin" >> "$GITHUB_PATH"
export PATH="$prefix/bin:$PATH"
pin_version() {
  node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).version || "")' "$1" 2>/dev/null
}
# Keep the installed versions identical to what the pins name: a
# version mismatch (a stale tree from another key) reinstalls.
if [ "$(pin_version "$prefix/lib/node_modules/tasks-axi/package.json")" = "$TASKS_AXI_PIN" ] &&
   [ "$(pin_version "$prefix/lib/node_modules/@earendil-works/pi-coding-agent/package.json")" = "$PI_CODING_AGENT_PIN" ]; then
  echo "npm tools restored from cache"
else
  # Pin the Pi package ($PI_CODING_AGENT_PIN): 1.5.1 changed an
  # internal pendingBashComponents shape the calm queued-row patch
  # relies on. Pin tasks-axi ($TASKS_AXI_PIN): the version the
  # unpinned install resolved, the repository's declared floor, and
  # the macOS job's pin.
  npm install -g "tasks-axi@$TASKS_AXI_PIN" "@earendil-works/pi-coding-agent@$PI_CODING_AGENT_PIN"
fi
tasks-axi --version
npm ls -g --depth 0 @earendil-works/pi-coding-agent
