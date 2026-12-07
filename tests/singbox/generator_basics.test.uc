let t = require("t");
let fixture = require("fixture");
let generator = require("singbox.generator");

function build(data, context) {
    fixture.seed(data);
    return generator.build(context ?? { service_address: "127.0.0.1" });
}

function refused(data) {
    return t.throws(() => build(data)).message;
}

t.test("a configuration without an enabled section or server is refused", () => {
    t.eq(refused({ settings: fixture.settings(), section: [] }), "no usable sections or servers");
});

t.test("a connection section without a single source does not count as usable", () => {
    t.eq(refused({
        settings: fixture.settings(),
        section: [ { ".name": "main", action: "connection" } ]
    }), "no usable sections or servers");
});

t.test("sing-box has something to run in a section that needs no source, one with a source, or an enabled server", () => {
    let runnable = (data) => {
        fixture.seed({ settings: fixture.settings(), ...data });
        return generator.runnable();
    };
    let link = fixture.links("main", [ "vless://u@a.example:443#A" ]);
    t.ok(!runnable({}), "the configuration the package ships");
    t.ok(!runnable({ section: [ { ".name": "main", action: "connection" } ] }), "a connection section without a source");
    t.ok(!runnable({ section: [ { ".name": "main", action: "connection", enabled: "0" } ], connection_link: link }), "a disabled section");
    t.ok(runnable({ section: [ { ".name": "main", action: "connection" } ], connection_link: link }));
    t.ok(runnable({ section: [ { ".name": "ads", action: "block", destinations: "ads.example" } ] }));
    t.ok(!runnable({ server: [ { ".name": "in", protocol: "vless" } ] }), "a server never switched on");
    t.ok(runnable({ server: [ { ".name": "in", protocol: "vless", enabled: "1" } ] }));
});

t.test("a disabled section is left out", () => {
    let config = build({
        settings: fixture.settings(),
        section: [
            { ".name": "off", action: "connection", enabled: "0" },
            { ".name": "on", action: "block", destinations: "ads.example" }
        ],
        connection_link: fixture.links("off", [ "vless://u@a.example:443#A" ])
    });
    for (let outbound in config.outbounds)
        t.ok(outbound.tag != "off", "disabled section produced an outbound");
});

t.test("a prepared Block API section keeps its DNS and route across both states", () => {
    let settings = fixture.settings({ block_api_clients: [ "192.168.1.50" ] });
    let section = { ".name": "section_827162", label: "block", action: "block", destinations: "target.example" };
    let other = { ".name": "other", action: "bypass", destinations: "other.example" };
    let off_context = { live_block: {} };
    let on_context = { live_block: {} };
    let off = build({ settings, section: [ { ...section, enabled: "0" }, other ] }, off_context);
    let on = build({ settings, section: [ { ...section, enabled: "1" }, other ] }, on_context);
    t.eq(off, on);
    t.eq(off_context.live_block.target.enabled, false);
    t.eq(on_context.live_block.target.enabled, true);
    let tag = off_context.live_block.target.tag;
    t.eq(filter(off.dns.rules, (r) => index(r.domain_suffix ?? [], "target.example") >= 0)[0].server, "fakeip-server");
    let reject = filter(off.route.rules, (r) => r.action == "reject" && r.type == "logical")[0];
    t.eq(reject.rules[0].domain_suffix, [ "target.example" ]);
    t.eq(reject.rules[1], { rule_set: [ tag ] });
    t.eq(off.route.rule_set[0].tag, tag);
});

t.test("Block API can resolve only the selected names without cache after the guarded reject", () => {
    let settings = fixture.settings({ block_api_clients: [ "192.168.1.50" ] });
    let section = { ".name": "block", action: "block", disable_dns_cache: "1", destinations: "target.example\nfull:exact.example" };
    let other = { ".name": "other", action: "bypass", destinations: "other.example" };
    let on = build({ settings, section: [ { ...section, enabled: "1" }, other ] });
    let off = build({ settings, section: [ { ...section, enabled: "0" }, other ] });
    t.eq(on, off);
    let resolve = filter(off.route.rules, (r) => r.action == "resolve");
    t.eq(resolve, [ {
        domain: [ "exact.example" ], domain_suffix: [ "target.example" ], action: "resolve",
        inbound: [ "tproxy-in", "tproxy6-in", "system-in", "system6-in" ],
        server: off.route.default_domain_resolver, disable_cache: true
    } ]);
    let guard = filter(off.route.rules, (r) => r.action == "reject" && r.type == "logical")[0];
    t.ok(index(off.route.rules, guard) < index(off.route.rules, resolve[0]));
    let dns = filter(off.dns.rules, (r) => index(r.domain_suffix ?? [], "target.example") >= 0)[0];
    t.eq(dns.server, "fakeip-server");
    t.eq(dns.domain, [ "exact.example" ]);
});

t.test("a disabled Block section keeps selective DNS with manual toggles, not its reject rule", () => {
    let settings = fixture.settings({ static_hosts_text: "192.0.2.5 static.target.example" });
    let section = {
        ".name": "manual", action: "block", disable_dns_cache: "1", enabled: "0",
        destinations: "target.example\n192.0.2.8", ports: [ "443" ], source_ip_cidr: [ "192.168.1.25" ]
    };
    let off = build({ settings, section: [ section ] });
    let resolve = filter(off.route.rules, (r) => r.disable_cache == true);
    t.eq(resolve, [ {
        type: "logical", mode: "and", action: "resolve", server: off.route.default_domain_resolver, disable_cache: true,
        rules: [ { domain_suffix: [ "target.example" ], inbound: [ "tproxy-in", "tproxy6-in" ], port: [ 443 ], source_ip_cidr: "192.168.1.25" },
            { domain: [ "static.target.example" ], invert: true } ]
    } ]);
    t.eq(filter(off.route.rules, (r) => r.action == "reject" && r.domain_suffix != null), []);
    let on = build({ settings, section: [ { ...section, enabled: "1" } ] });
    t.eq(length(filter(on.route.rules, (r) => r.action == "reject" && r.domain_suffix != null)), 1);
    t.eq(on.dns.rules, off.dns.rules);
});

t.test("each build reads the configuration committed at that moment", () => {
    let first = build({
        settings: fixture.settings(),
        section: [ { ".name": "main", action: "connection" } ],
        connection_link: fixture.links("main", [ "vless://u@a.example:443#A" ])
    });
    let second = build({
        settings: fixture.settings(),
        section: [ { ".name": "other", action: "connection" } ],
        connection_link: fixture.links("other", [ "vless://u@b.example:443#B" ])
    });
    let tags = map(second.outbounds, (o) => o.tag);
    t.contains(tags, "other");
    t.excludes(tags, "main");
    t.contains(map(first.outbounds, (o) => o.tag), "main");
});

t.done();
