// The ports of the web interface.
//
// The imported firewall rules open the ports of the source. If the source had
// its web interface on another port, for example because a reverse proxy uses
// 443, a rule that opens 443 to the Internet would publish LuCI. LuCI
// therefore moves to the port of the source and never takes a proxy's port.

'use strict';

import { at, txt, flag } from './xml.uc';
import { int_in } from './util.uc';

export function read(root, model) {
	let gui = at(root, 'system/webgui');

	model.webgui = {
		http_only: txt(gui, 'protocol') == 'http',
		port: int_in(txt(gui, 'port'), 1, 65535),
		redirect: !flag(gui, 'disablehttpredirect'),
	};
};

export function emit(ctx) {
	let g = ctx.model.webgui;
	let used = ctx.model.proxy_ports ?? {};
	let main = g.port ?? (g.http_only ? 80 : 443);
	let redirect = (!g.http_only && g.redirect && main != 80) ? 80 : null;

	if (used[main]) {
		let old = main;

		main = filter(g.http_only ? [ 8080, 8081, 18080 ] : [ 8443, 10443, 18443 ], (p) => !used[p])[0];
		ctx.approx(`Web interface: port ${old} belongs to the reverse proxy of the source; LuCI uses ${g.http_only ? 'http' : 'https'} port ${main}.`);
	}
	else if (main != (g.http_only ? 80 : 443)) {
		ctx.conv(`Web interface: LuCI uses ${g.http_only ? 'http' : 'https'} port ${main}, as in the source.`);
	}

	if (redirect && used[redirect])
		redirect = null;

	let listen = (p) => p ? [ `0.0.0.0:${p}`, `[::]:${p}` ] : [];

	ctx.op('uhttpd', 'section', 'main', 'uhttpd', {
		listen_http: listen(g.http_only ? main : redirect),
		listen_https: listen(g.http_only ? null : main),
		redirect_https: g.http_only ? '0' : '1',
	});
	ctx.web_ports = filter([ main, redirect ], (p) => p);
};
