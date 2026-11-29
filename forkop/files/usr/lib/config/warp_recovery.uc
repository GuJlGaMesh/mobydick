let common = require("core.common");
let url = require("core.url");
let connections = require("config.connections");

const MAX_CHECK_URLS = 6;
const YOUTUBE_CHECK_URLS = [
    "https://www.youtube.com/robots.txt",
    "https://i.ytimg.com/vi/jNQXAC9IVRw/default.jpg",
    "https://redirector.googlevideo.com/report_mapping?di=no"
];

function enabled(tunnel) {
    return lc(common.option(tunnel, "kind", "")) == "warp" && common.bool_option(tunnel, "warp_auto_recovery", false);
}

function youtube_domain(host) {
    return match(host, /(^|\.)(youtube\.com|youtube-nocookie\.com|youtu\.be|ytimg\.com|googlevideo\.com)$/) != null;
}

function check_urls(section, tunnel) {
    let configured = uniq(filter(map(common.list_option(tunnel, "warp_check_url"), (value) => trim(common.as_string(value))),
        (value) => value != ""));
    if (length(configured) > 0)
        return configured;

    let destinations = connections.destinations(section);
    let hosts = uniq(map([ ...destinations.domain, ...destinations.domain_suffix ], (name) => replace(name, /^\./, "")));
    let lists = [ ...connections.community_lists(section), ...connections.rule_sets(section), ...connections.rule_sets_with_subnets(section) ];
    let youtube = index(lists, "youtube") >= 0 || length(filter(hosts, youtube_domain)) > 0;
    return [ ...(youtube ? YOUTUBE_CHECK_URLS : []),
        ...map(filter(hosts, (host) => index(host, ".") >= 0 && !youtube_domain(host)), (host) => "https://" + host + "/") ];
}

function check_host(value) {
    let authority = match(value, /^https?:\/\/([^\/?#]+)/)?.[1] ?? "";
    return index(authority, "@") >= 0 ? "" : url.host(authority);
}

function valid_check_url(value) {
    return check_host(value) != "" && match(value, /[[:space:][:cntrl:]]/) == null;
}

// The loopback username selects the tunnel. The password changes with the profile,
// so a check of a trial profile can only use the listener that loaded it.
function check_password(profile_id) {
    let hash = 5381;
    for (let i = 0; i < length(profile_id); i++)
        hash = (hash * 33 + ord(substr(profile_id, i, 1))) % 4294967296;
    return sprintf("%08x", hash);
}

return { enabled, check_urls, check_host, valid_check_url, check_password, MAX_CHECK_URLS };
