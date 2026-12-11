let t = require("t");
let fs = require("fs");
let fixture = require("fixture");
let stub = require("stub");
let common = require("core.common");
let exec = require("core.exec");
let url = require("core.url");
let clash = require("singbox.clash_api");
let health = require("service.health");
let download = require("singbox.urltest_download");
let speed = require("service.urltest_download");

t.test("a measurement requires a complete 512 KiB transfer and records transfer failures", () => {
    let probe = { user: "urltest@video", password: "test-token" };
    let address = "https://example.test/sample";
    let argv = speed.probe_command(probe, address);
    t.eq(argv[index(argv, "--proxy") + 1], "socks5h://127.0.0.1:4537");
    t.eq(argv[index(argv, "--proxy-user") + 1], "urltest@video:test-token");
    t.eq(argv[index(argv, "--noproxy") + 1], "");
    t.eq(argv[index(argv, "--max-time") + 1], "10");
    t.eq(argv[index(argv, "--range") + 1], "0-524287");
    t.eq(argv[index(argv, "--max-filesize") + 1], "524288");
    t.eq(argv[length(argv) - 1], address);
    t.eq(speed.measurement("a", { status: 0, output: "200 524288 102400" }).bytes_per_second, 102400);
    t.eq(speed.measurement("a", { status: 0, output: "206 524288 204800" }).bytes_per_second, 204800);
    t.eq(speed.measurement("a", { status: 0, output: "204 0 0" }).bytes_per_second, 0);
    t.eq(speed.measurement("a", { status: 0, output: "200 524287 204800" }).bytes_per_second, 0);
    t.eq(speed.measurement("a", { status: 28, output: "206 1024 204800" }),
        { tag: "a", exit_code: 28, bytes: 1024, http_status: 206, bytes_per_second: 0 });
});

function samples(a, b, c) {
    return { a: { tag: "a", bytes_per_second: a }, b: { tag: "b", bytes_per_second: b }, c: { tag: "c", bytes_per_second: c } };
}

t.test("two rounds with a clearly faster node switch to this round's best, and a failing node gets two strikes", () => {
    let state = {};
    t.eq(speed.choose(state, "a", "a", samples(1000, 1249, 900)), "");
    t.eq(state.candidate, "");
    t.eq(speed.choose(state, "a", "a", samples(1000, 1250, 900)), "");
    t.eq(speed.choose(state, "a", "a", samples(1000, 1250, 2000)), "c");
    state = {};
    t.eq(speed.choose(state, "c", "a", samples(1000, 900, 1100)), "");
    t.eq(speed.choose(state, "c", "a", samples(1000, 900, 1099)), "");
    t.eq(speed.choose(state, "c", "a", samples(1000, 900, 1099)), "a");
    t.eq(speed.choose(state, "a", "a", samples(0, 1000, 1500)), "");
    t.eq(state.failures, 1);
    t.eq(speed.choose(state, "a", "a", samples(0, 1000, 1500)), "c");
    t.eq(speed.choose(state, "a", "a", samples(0, 0, 0)), "");
});

t.test("a node that keeps timing out is not chosen even when this sample is fast", () => {
    let pool = { history: { b: [ { bps: 0, ok: 0 }, { bps: 0, ok: 0 }, { bps: 1500000, ok: 1 } ] } };
    let state = {};
    t.eq(speed.choose(state, "a", "a", samples(100000, 1500000, 90000), pool), "");
    t.eq(speed.choose(state, "a", "a", samples(100000, 1500000, 90000), pool), "");
});

t.test("confirmation and manual checks bypass the configured interval and switch only the intended group", () => {
    let dir = stub.tmpdir();
    download.paths.plan = dir + "/plan.json";
    let paths = { lock: dir + "/lock", config: dir + "/forkop" };
    let main_path = dir + "/sing-box.json";
    fixture.seed({ settings: { config_path: main_path } });
    fs.writefile(paths.config, "original UCI");
    fs.writefile(main_path, "original core");
    let test = { id: "speed", tag: "YouTube/Скорость", section: "YouTube", url: "https://example.test/data",
        interval: 180, preferred: "YouTube/primary",
        probe: { tag: "YouTube/Скорость/download-check", user: "probe", password: "test" } };
    t.ok(download.write_plan([ test ]));

    let tags = [ test.preferred, "provider/fast", "YouTube/backup" ];
    let selected = tags[0];
    let measuring = tags[0];
    let switches = [];
    let logs = [];
    let probes = [];
    let now = 1;
    let fastest_works = true;
    let edit_during_probe = false;
    health.sing_box_service_running = () => true;
    common.monotonic_ms = () => now;
    clash.controller = () => ({ endpoint: "127.0.0.1:9090" });
    clash.exchange = (api, method, path, options) => {
        let group = path == "/proxies/" + url.percent_encode(test.tag);
        let probe = path == "/proxies/" + url.percent_encode(test.probe.tag);
        if (method == "PUT") {
            let wanted = json(options.body).name;
            if (probe)
                measuring = wanted;
            else {
                t.ok(group);
                selected = wanted;
                push(switches, wanted);
            }
            return { status: 204 };
        }
        if (path == "/connections") {
            return { status: 200, value: { connections: [
                { chains: [ tags[0], test.tag, test.section ] },
                { chains: [ tags[1], test.tag, test.section ] },
                { chains: [ tags[1], test.probe.tag ] }
            ] } };
        }
        let value = group || probe ? { type: "Selector", all: tags, now: group ? selected : measuring } :
            path == "/proxies/YouTube" ? { now: test.tag } : { type: "Socks" };
        return { status: 200, body: sprintf("%J", value) };
    };
    exec.combined = (argv) => {
        t.eq(argv[index(argv, "--proxy-user") + 1], "probe:test");
        push(probes, measuring);
        if (edit_during_probe)
            fs.writefile(paths.config, "changed UCI");
        if (measuring == tags[1] && !fastest_works)
            return { status: 97, output: "000 0 0" };
        let rate = measuring == tags[1] ? 160000 : measuring == tags[0] ? 100000 : 60000;
        return { status: 0, output: "200 524288 " + rate };
    };
    exec.log = (level, message) => push(logs, [ level, message ]);

    let state = {};
    function measure_all() {
        for (let tag in tags)
            state = speed.check(paths, state);
    }
    t.eq(speed.status(test.tag, "measurements").phase, "waiting");
    state = speed.check(paths, state);
    t.eq(speed.status(test.tag, "measurements").phase, "running");
    for (let i = 1; i < length(tags); i++)
        state = speed.check(paths, state);
    let first = speed.status(test.tag, "measurements");
    t.eq(first.confirming, tags[1]);
    t.eq(map(first.measurements, (sample) => sample.bytes_per_second), [ 100000, 160000, 60000 ]);
    t.eq(switches, []);
    now = 5001;
    measure_all();
    t.eq(probes, tags);

    now = 10001;
    measure_all();
    t.eq(probes, [ ...tags, tags[1], tags[2], tags[0] ]);
    t.eq(switches, [ tags[1] ]);
    t.eq(logs, [ [ "info", "URLTest 'YouTube/Скорость' switched server for section 'YouTube' from 'YouTube/primary' (97 KiB/s) to 'provider/fast' (156 KiB/s)" ] ]);
    t.eq(speed.status(test.tag).routes, { selected: [ test.tag, tags[1] ],
        connections: { [tags[0]]: 1, [tags[1]]: 1 } });

    fastest_works = false;
    t.eq(speed.request(test.tag).phase, "queued");
    measure_all();
    t.eq(switches, [ tags[1] ]);
    speed.request(test.tag);
    measure_all();
    t.eq(switches, [ tags[1], tags[0] ]);
    t.eq(filter(speed.status(test.tag, "measurements").measurements, (sample) => sample.tag == tags[1])[0].exit_code, 97);
    t.eq(fs.readfile(main_path), "original core");

    fastest_works = true;
    speed.request(test.tag);
    measure_all();
    edit_during_probe = true;
    now += 10000;
    measure_all();
    t.eq(switches, [ tags[1], tags[0] ]);
    t.eq(fs.readfile(main_path), "original core");
    t.ok(download.write_plan([]));
    t.eq(fs.stat(download.group_file(test.id, "status")), null);
    t.eq(speed.check(paths, state), {});
});

t.test("a fresh one-shot process continues the saved schedule instead of starting a round at once", () => {
    let dir = stub.tmpdir();
    download.paths.plan = dir + "/plan.json";
    let test = { id: "speed", tag: "Group", section: "Group", url: "https://example.test/data",
        interval: 180, probe: { tag: "Group/download-check", user: "probe", password: "test" } };
    t.ok(download.write_plan([ test ]));

    let now = common.now_seconds();
    download.save_status(test, { phase: "complete", next_at: now + 120, selected: "a", measurements: [] });
    let states = speed.restore_states();
    t.ok(states[test.id].next > common.monotonic_ms() + 100000);

    download.save_status(test, { phase: "complete", next_at: now - 5, confirming: "Group/fast", measurements: [] });
    states = speed.restore_states();
    t.ok(states[test.id].next <= common.monotonic_ms());
    t.eq(states[test.id].candidate, "Group/fast");

    t.ok(download.write_plan([]));
});

t.test("the pool keeps the stable nodes with a slice of every provider", () => {
    let pool = { history: {
        "main/sub1/fast": [ { bps: 900000, ok: 1 }, { bps: 950000, ok: 1 } ],
        "main/sub1/slow": [ { bps: 100000, ok: 1 } ],
        "main/sub2/good": [ { bps: 600000, ok: 1 }, { bps: 620000, ok: 1 } ],
        "main/sub2/bad": [ { bps: 900000, ok: 1 }, { bps: 0, ok: 0 }, { bps: 0, ok: 0 } ],
        "main/sub3/a": [ { bps: 800000, ok: 1 } ],
        "main/sub3/b": [ { bps: 700000, ok: 1 } ]
    } };
    let tags = [ "main/sub1/fast", "main/sub1/slow", "main/sub2/good", "main/sub2/bad", "main/sub3/a", "main/sub3/b" ];
    let nodes = speed.rank_pool(pool, tags, 4);
    t.eq(length(nodes), 4);
    t.ok(index(nodes, "main/sub1/fast") >= 0);
    t.ok(index(nodes, "main/sub2/good") >= 0);
    t.ok(index(nodes, "main/sub3/a") >= 0);
    t.ok(index(nodes, "main/sub3/b") >= 0);
    t.eq(index(nodes, "main/sub1/slow"), -1);
    t.eq(index(nodes, "main/sub2/bad"), -1);
    t.eq(speed.provider_of("main/sub1/Netherlands"), "sub1");
});

t.test("a scan is due without history, on a changed candidate set, or on the interval", () => {
    let test = { pool_size: 10, scan_interval: 3600 };
    t.eq(speed.scan_due({}, test, [ "a" ], 100), true);
    t.eq(speed.scan_due({ signature: "[ \"a\" ]", scanned_at: 100 }, test, [ "a" ], 200), false);
    t.eq(speed.scan_due({ signature: "[ \"a\" ]", scanned_at: 100 }, test, [ "a", "b" ], 200), true);
    t.eq(speed.scan_due({ signature: "[ \"a\" ]", scanned_at: 100 }, test, [ "a" ], 3700), true);
    t.eq(speed.scan_due({}, { pool_size: 0 }, [ "a" ], 100), false);
});

t.test("the rolling history forgets nodes the subscription no longer offers", () => {
    let pool = { history: { keep: [ { bps: 1, ok: 1 } ], gone: [ { bps: 1, ok: 1 } ] } };
    speed.prune_history(pool, [ "keep" ]);
    t.eq(index(keys(pool.history), "gone"), -1);
    t.eq(index(keys(pool.history), "keep"), 0);
});

t.test("an idle section waits for its idle interval and an active one for the check interval", () => {
    let test = { interval: 180, idle_interval: 1800 };
    t.eq(speed.round_interval(test, true), 180);
    t.eq(speed.round_interval(test, false), 1800);
    t.eq(speed.round_interval(test, null), 180);
    t.eq(speed.round_interval({ interval: 600, idle_interval: 300 }, false), 600);
});

t.done();
