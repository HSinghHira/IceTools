# IceTools: Caddy in front of nginx, on all three published ports.
# icetools-init fills in the @...@ parts and writes /etc/icetools/Caddyfile.
#
# HTTPS with IceTools' own local certificate authority (no domain needed):
#   - certificates are made on first use for whatever name or IP the browser
#     asks for (on-demand, approved by the gateway's /tls-ask)
#   - browsers that send no name (opened by IP) get the ICETOOLS_ADDRESS one
#   - plain http:// on the same port is redirected to https://
#   - the root certificate lives in /data/caddy and is served at /ca.crt

{
	admin off
	persist_config off
	skip_install_trust
	storage file_system @CADDY_DATA@
	log default {
		output stdout
		level WARN
	}
@HTTPS_GLOBAL@
}

(to_nginx) {
	reverse_proxy {args[0]} {
		flush_interval -1
	}
}

@SCHEME@://:8443 {
@TLS@
	import to_nginx 127.0.0.1:8080
}

@SCHEME@://:8444 {
@TLS@
	import to_nginx 127.0.0.1:8081
}

@SCHEME@://:8445 {
@TLS@
	import to_nginx 127.0.0.1:8082
}
