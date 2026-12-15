# Candidate fixes for a failing stage C build, tried in name order inside one dispatch.
# Each fix-*.sh runs with $HOME/work (build dirs), $HOME/sw (sources) and $ROOT already set, may call
# $HOME/work/configure-stageC.sh to re-configure with the first attempt's exact flags, and must be idempotent.
# A candidate is kept only if 'ninja -C $HOME/work/b-sw swiftFrontendTool' then succeeds.
