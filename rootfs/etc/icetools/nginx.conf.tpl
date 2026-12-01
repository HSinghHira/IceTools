# IceTools nginx. icetools-init fills in the @...@ ports and turns each
# "#OFF:" plus a tool id, alone on a line, into nothing (tool on) or a redirect (tool off).
#
# nginx only listens on 127.0.0.1: Caddy (HTTPS, icetools-init writes its
# Caddyfile) is in front of all three ports and sets X-Forwarded-Proto.
#
# Every tool asks the gateway first (auth_request /_auth). Without a valid
# session the browser is sent to /login on the main port.

user www-data;
worker_processes auto;
pid /run/nginx-icetools.pid;
error_log /dev/stderr warn;

events {
    worker_connections 1024;
}

http {
    include /etc/nginx/mime.types;
    types {
        text/javascript mjs;
    }
    default_type application/octet-stream;
    access_log off;
    sendfile on;
    server_tokens off;
    # Relative redirects keep whatever host and port the browser used.
    absolute_redirect off;

    # Caddy (TLS, in front) is the only client; take the visitor's address
    # from it so the gateway's failed-login limit works per address.
    set_real_ip_from 127.0.0.1;
    real_ip_header X-Forwarded-For;

    map $http_upgrade $connection_upgrade {
        default upgrade;
        ''      close;
    }
    map $http_x_forwarded_proto $fwd_proto {
        default $http_x_forwarded_proto;
        ''      $scheme;
    }

    # ================= main port: dashboard + tools on paths =================
    server {
        listen 127.0.0.1:8080 default_server;
        root /srv/web;
        client_max_body_size 0;

        location = /_auth {
            internal;
            proxy_pass http://127.0.0.1:9000/auth;
            proxy_pass_request_body off;
            proxy_set_header Content-Length "";
            proxy_set_header X-Real-IP $remote_addr;
        }
        location @login {
            return 302 /login?next=$uri;
        }

        # Caddy asks the gateway directly; not from outside.
        location = /tls-ask { return 404; }

        # The gateway: login, first-run setup, account, dashboard, /trust,
        # /ca.crt (IceTools' public root certificate).
        location / {
            proxy_pass http://127.0.0.1:9000;
            proxy_http_version 1.1;
            proxy_set_header Host $http_host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $fwd_proto;
        }

        location = /cyberchef { return 301 /cyberchef/; }
        location /cyberchef/ {
            #OFF:cyberchef
            auth_request /_auth;
            error_page 401 = @login;
            try_files $uri $uri/ =404;
        }

        location = /it-tools { return 301 /it-tools/; }
        location /it-tools/ {
            #OFF:it-tools
            auth_request /_auth;
            error_page 401 = @login;
            try_files $uri $uri/ /it-tools/index.html;
        }

        location = /x-tools { return 301 /x-tools/; }
        location /x-tools/ {
            #OFF:x-tools
            auth_request /_auth;
            error_page 401 = @login;
            try_files $uri $uri/ /x-tools/index.html;
        }

        # BentoPDF: its own headers (cross-origin isolation for its WebAssembly)
        # and its pre-compressed LibreOffice files, as in upstream's nginx.conf.
        location = /bentopdf { return 301 /bentopdf/; }
        location /bentopdf/ {
            #OFF:bentopdf
            auth_request /_auth;
            error_page 401 = @login;
            include /etc/icetools/bentopdf-headers.conf;
            gzip_static on;
            location ~* /libreoffice-wasm/soffice\.wasm\.gz$ {
                gzip off;
                types {} default_type application/wasm;
                add_header Content-Encoding gzip;
                add_header Vary "Accept-Encoding";
                include /etc/icetools/bentopdf-headers.conf;
            }
            location ~* /libreoffice-wasm/soffice\.data\.gz$ {
                gzip off;
                types {} default_type application/octet-stream;
                add_header Content-Encoding gzip;
                add_header Vary "Accept-Encoding";
                include /etc/icetools/bentopdf-headers.conf;
            }
            try_files $uri $uri.html $uri/index.html =404;
        }

        # ConvertX serves itself under /convertx (WEBROOT), so the path is kept.
        location = /convertx { return 301 /convertx/; }
        location /convertx/ {
            #OFF:convertx
            auth_request /_auth;
            error_page 401 = @login;
            proxy_pass http://127.0.0.1:3000;
            proxy_http_version 1.1;
            proxy_set_header Host $http_host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $fwd_proto;
            proxy_request_buffering off;
            proxy_buffering off;
            proxy_read_timeout 3600s;
            proxy_send_timeout 3600s;
        }

        # Stirling-PDF serves itself under /stirling-pdf (SYSTEM_ROOTURIPATH).
        location = /stirling-pdf { return 301 /stirling-pdf/; }
        location /stirling-pdf/ {
            #OFF:stirling-pdf
            auth_request /_auth;
            error_page 401 = @login;
            proxy_pass http://127.0.0.1:8090;
            proxy_http_version 1.1;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_set_header Host $http_host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $fwd_proto;
            proxy_request_buffering off;
            proxy_read_timeout 3600s;
            proxy_send_timeout 3600s;
        }
    }

    # ================= OmniTools: its own port (it only works at /) =================
    server {
        listen 127.0.0.1:8081;
        root /srv/omnitools;
        client_max_body_size 10m;

        location = /_auth {
            internal;
            proxy_pass http://127.0.0.1:9000/auth;
            proxy_pass_request_body off;
            proxy_set_header Content-Length "";
            proxy_set_header X-Real-IP $remote_addr;
        }
        location @login {
            return 302 $fwd_proto://$host:@ICETOOLS_PORT@/login?next=$fwd_proto://$host:@OMNITOOLS_PORT@$uri;
        }
        location / {
            #OFF:omnitools
            auth_request /_auth;
            error_page 401 = @login;
            try_files $uri $uri/ /index.html;
        }
    }

    # ================= VERT: its own port (it only works at /), vertd on /vertd/ =================
    server {
        listen 127.0.0.1:8082;
        root /srv/vert;
        client_max_body_size 10m;

        add_header X-Frame-Options "SAMEORIGIN" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header Referrer-Policy "strict-origin-when-cross-origin" always;

        location = /_auth {
            internal;
            proxy_pass http://127.0.0.1:9000/auth;
            proxy_pass_request_body off;
            proxy_set_header Content-Length "";
            proxy_set_header X-Real-IP $remote_addr;
        }
        location @login {
            return 302 $fwd_proto://$host:@ICETOOLS_PORT@/login?next=$fwd_proto://$host:@VERT_PORT@$uri;
        }

        # vertd: uploads, downloads and the /api/ws progress socket. No size
        # limit here (MAX_UPLOAD_BYTES limits it in vertd), no buffering.
        location /vertd/ {
            #OFF:vert
            auth_request /_auth;
            proxy_pass http://127.0.0.1:24153/;
            proxy_http_version 1.1;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_set_header Host $http_host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $fwd_proto;
            client_max_body_size 0;
            proxy_request_buffering off;
            proxy_buffering off;
            proxy_read_timeout 3600s;
            proxy_send_timeout 3600s;
        }
        location / {
            #OFF:vert
            auth_request /_auth;
            error_page 401 = @login;
            try_files $uri $uri/ /index.html;
        }
    }
}
