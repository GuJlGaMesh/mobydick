let fs = require("fs");
let common = require("core.common");
let connections = require("config.connections");

const SAMPLE_BYTES = 512 * 1024;
const DEFAULT_URL = "https://speed.cloudflare.com/__down?bytes=" + SAMPLE_BYTES;
const MIN_INTERVAL_SECONDS = 60;
let paths = { plan: "/var/run/forkop/urltest-download/plan.json" };

function enabled(section, id) {
    return connections.urltest_check_mode(section, id) == "download";
}

function test_url(section, id) {
    return trim(connections.urltest_download_url(section, id)) || DEFAULT_URL;
}

function write_plan(tests) {
    if (length(tests) == 0)
        return fs.stat(paths.plan) == null || fs.unlink(paths.plan);
    let text = sprintf("%J\n", tests);
    if (fs.readfile(paths.plan) == text)
        return true;
    let directory = common.parent_dir(paths.plan);
    if (fs.lstat(directory) == null &&
        !(common.ensure_dir(common.parent_dir(directory)) && fs.mkdir(directory, 0700)))
        return false;
    return common.write_file_atomic(paths.plan, text);
}

return { paths, enabled, test_url, write_plan, SAMPLE_BYTES, MIN_INTERVAL_SECONDS };
