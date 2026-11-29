let t = require("t");
let fs = require("fs");
let fixture = require("fixture");
let stub = require("stub");
let common = require("core.common");
let exec = require("core.exec");
let clash = require("singbox.clash_api");
let health = require("service.health");
let download = require("singbox.urltest_download");
let speed = require("service.urltest_download");

t.test("a speed measurement requires a complete 512 KiB transfer", () => {
    let member = { user: "urltest@video/vless", password: "test-token" };
    let address = "https://example.test/sample";
    let argv = speed.probe_command(member, address);
    t.eq(argv[index(argv, "--proxy") + 1], "socks5h://127.0.0.1:4537");
    t.eq(argv[index(argv, "--proxy-user") + 1], "urltest@video/vless:test-token");
    t.eq(argv[index(argv, "--noproxy") + 1], "");
    t.eq(argv[index(argv, "--range") + 1], "0-524287");
    t.eq(argv[index(argv, "--max-filesize") + 1], "524288");
    t.eq(argv[length(argv) - 1], address);
    t.eq(speed.rate({ status: 0, output: "200 524288 102400" }), 102400);
    t.eq(speed.rate({ status: 0, output: "206 524288 204800" }), 204800);
    t.eq(speed.rate({ status: 0, output: "204 0 0" }), 0);
    t.eq(speed.rate({ status: 0, output: "200 524287 204800" }), 0);
    t.eq(speed.rate({ status: 18, output: "206 524288 204800" }), 0);
    t.eq(speed.rate({ status: 7, output: "000 0 0" }), null);
    t.eq(speed.rate({ status: 97, output: "000 0 0" }), 0);
});

t.test("two measurements confirm a speed advantage and an unavailable member fails over immediately", () => {
    let state = {};
    t.eq(speed.choose(state, "vless", 1000, 1249), "");
    t.eq(speed.choose(state, "vless", 1000, 1250), "");
    t.eq(speed.choose(state, "vless", 1000, 1250), "warp");
    state = {};
    t.eq(speed.choose(state, "warp", 1000, 1100), "");
    t.eq(speed.choose(state, "warp", 1000, 1099), "");
    t.eq(speed.choose(state, "warp", 1000, 1099), "vless");
    t.eq(speed.choose(state, "warp", 1000, 0), "vless");
    t.eq(speed.choose(state, "vless", 0, 1000), "warp");
    t.eq(speed.choose(state, "vless", 0, 0), "");
    t.eq(speed.choose(state, "vless", null, 1000), "");
});

t.test("only the generated selector changes and a pending config change cancels a switch", () => {
    let dir = stub.tmpdir();
    download.paths.plan = dir + "/plan.json";
    let paths = { lock: dir + "/lock", config: dir + "/forkop" };
    let main_path = dir + "/sing-box.json";
    fixture.seed({ settings: { config_path: main_path } });
    fs.writefile(paths.config, "original UCI");
    fs.writefile(main_path, "original core");
    let test = { tag: "YouTube/Скорость", url: "https://example.test/data", interval: 180,
        vless: { tag: "YouTube/VLESS", user: "vless", password: "test" },
        warp: { tag: "YouTube/WARP", user: "warp", password: "test" } };
    t.ok(download.write_plan([ test ]));

    let selected = test.vless.tag;
    let switches = [];
    let probes = [];
    let now = 1;
    let warp_result = { status: 0, output: "200 524288 160000" };
    let edit_during_probe = false;
    health.sing_box_service_running = () => true;
    common.monotonic_ms = () => now;
    clash.controller = () => ({ endpoint: "127.0.0.1:9090" });
    clash.exchange = (api, method, path, options) => {
        t.eq(api.endpoint, "127.0.0.1:9090");
        t.eq(path, "/proxies/YouTube%2F%D0%A1%D0%BA%D0%BE%D1%80%D0%BE%D1%81%D1%82%D1%8C");
        if (method == "PUT") {
            selected = json(options.body).name;
            push(switches, selected);
            return { status: 204 };
        }
        return { status: 200, body: sprintf("%J", { type: "Selector", all: [ test.vless.tag, test.warp.tag ], now: selected }) };
    };
    exec.combined = (argv) => {
        let user = split(argv[index(argv, "--proxy-user") + 1], ":")[0];
        push(probes, user);
        if (edit_during_probe)
            fs.writefile(paths.config, "changed UCI");
        return user == "warp" ? warp_result : { status: 0, output: "200 524288 100000" };
    };
    exec.log = () => {};

    let state = speed.check(paths, {});
    t.eq(switches, []);
    t.eq(probes, [ "vless", "warp" ]);
    now = 60001;
    state = speed.check(paths, state);
    t.eq(probes, [ "vless", "warp" ]);
    now = 180001;
    state = speed.check(paths, state);
    t.eq(probes, [ "vless", "warp", "warp", "vless" ]);
    t.eq(switches, [ test.warp.tag ]);
    t.eq(fs.readfile(main_path), "original core");

    warp_result = { status: 97, output: "000 0 0" };
    now += 180000;
    edit_during_probe = true;
    state = speed.check(paths, state);
    t.eq(switches, [ test.warp.tag ]);
    edit_during_probe = false;
    now += 180000;
    state = speed.check(paths, state);
    t.eq(switches, [ test.warp.tag, test.vless.tag ]);
    t.eq(fs.readfile(main_path), "original core");
    t.ok(download.write_plan([]));
    t.eq(speed.check(paths, state), {});
});

t.done();
