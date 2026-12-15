#!/usr/bin/env bash
# post-job.sh --config /run/factory/config/post-job.json
#
# Dispatches to the post-job phase selected by the configuration's "phase"
# field:
#   export   -> export-workspace.sh   (credential-free, workspace mounted)
#   publish  -> publish-workspace.sh  (trusted, credentials mounted, no workspace)
#
# The post-job is never started automatically; the Orchestrator decides
# whether a run was successful and whether finalization should occur.

# shellcheck source=lib/common.sh
source /opt/factory/lib/common.sh

factory_init post-job post-job
if [[ $# -ne 2 || "$1" != "--config" || "$2" != /* ]]; then
  fail_early post-job "${EXIT_USAGE}" usage_error "usage: post-job.sh --config <absolute-path-to-json>"
fi
config_path="$2"

phase=""
if [[ -f "${config_path}" && ! -L "${config_path}" ]]; then
  phase="$(jq -r 'if type == "object" then (.phase // "") else "" end' -- "${config_path}" 2>/dev/null || true)"
fi

case "${phase}" in
  export) script=/opt/factory/bin/export-workspace.sh ;;
  publish) script=/opt/factory/bin/publish-workspace.sh ;;
  *)
    fail_early post-job "${EXIT_INVALID_CONFIG}" invalid_configuration \
      "configuration must be a readable JSON file with \"phase\": \"export\" or \"publish\": ${config_path}"
    ;;
esac

# Hand over the original stdout and stop this script's cleanup trap.
trap - EXIT INT TERM HUP
cd /
factory_cleanup
exec 1>&3 3>&-
exec "${script}" --config "${config_path}"
