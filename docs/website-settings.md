# Website settings at startup

A website runs in the visitor's browser, so it cannot read the container's
environment variables. Build tools such as Vite put settings like the API address
into the files when the image is built. That address is then fixed.

**Until a site follows this guide, do not copy its staging image to production.** The
production site would call the staging API.

Instead, the container writes a small `config.js` from `API_URL` each time it starts,
and the page loads that file first. The same image then works everywhere.

These steps are for Vite with `nginxinc/nginx-unprivileged`, listening on port 8080.

## 1. Write config.js at startup

`docker/nginx/40-write-config.sh`:

```sh
#!/bin/sh
# Writes API_URL where the browser can read it. nginx runs this at startup.
API_URL=${API_URL:-}
case "$API_URL" in
    http://?* | https://?*) ;;
    *) echo "API_URL must be set to an http(s) address." >&2; exit 1 ;;
esac
case "$API_URL" in
    *[!A-Za-z0-9._~:/-]*) echo "API_URL contains characters that are not allowed." >&2; exit 1 ;;
esac
printf 'window.APP_CONFIG = { apiUrl: "%s" };\n' "$API_URL" > /tmp/config.js
```

If `API_URL` is missing or wrong, the container stops and says why. The second check
keeps quotes and scripts out of the page.

## 2. Serve it without caching

In `docker/nginx/default.conf`, inside `server { }`:

```nginx
location = /config.js {
    alias /tmp/config.js;
    default_type application/javascript;
    add_header Cache-Control "no-store";
}
```

Without `no-store`, browsers could keep using an old address.

## 3. Add both to the image

In the `Dockerfile`, in the nginx stage:

```dockerfile
COPY docker/nginx/default.conf /etc/nginx/conf.d/default.conf
COPY --chmod=755 docker/nginx/40-write-config.sh /docker-entrypoint.d/
```

`--chmod=755` matters: nginx skips scripts that are not executable. Also remove any
check that requires `.env.production`, and add that file to `.dockerignore`, so no
address is built in.

## 4. Load it before the app

In `index.html`, above the app's own script:

```html
<script src="/config.js"></script>
```

## 5. Read it in the app

```ts
declare global {
  interface Window {
    APP_CONFIG?: { apiUrl: string };
  }
}

export function apiUrl(): string {
  const url = window.APP_CONFIG?.apiUrl ?? import.meta.env.VITE_API_URL;
  if (!url) throw new Error("API_URL is not set.");
  return url;
}
```

Use this everywhere the site read `import.meta.env.VITE_API_URL` before.

## 6. Keep local development working

Create an empty `public/config.js`. The development server then has a file to serve,
and the app uses `VITE_API_URL` from your `.env.local`. In the container, nginx serves
the generated file instead of this one.

## 7. Check it

```sh
docker run --rm -e API_URL=https://api.example.com -p 8080:8080 my-app:local
curl -i localhost:8080/config.js
```

The answer contains the address and `Cache-Control: no-store`. Run it again with
another `API_URL`: the address changes without a new build. Without `API_URL`, the
container stops.

On Kubernetes, set `API_URL` as in [`website.yaml`](../templates/k8s/website.yaml).
