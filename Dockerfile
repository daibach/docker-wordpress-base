# syntax=docker/dockerfile:1
# check=skip=InvalidDefaultArgInFrom
# cedyrn/wordpress-parent: the official WordPress image with the document root
# moved to /var/www/wordpress and Apache and PHP hardened.

# No defaults: versions come only from versions.json, so a build without
# them fails rather than using a version set here.
ARG WORDPRESS_VERSION
ARG PHP_VERSION

FROM wordpress:${WORDPRESS_VERSION}-php${PHP_VERSION}-apache

# Composer, for apps to install plugins, themes and other dependencies in
# their own builds
COPY --from=composer:2.11.3 /usr/bin/composer /usr/local/bin/composer

# Install Debian updates. Upstream only rebuilds its image for WordPress and
# PHP releases, so security fixes would otherwise wait for the next one.
# confold keeps upstream's changes to Apache's config files. unzip is for
# Composer, which otherwise falls back to PHP's zip extension.
RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
  && apt-get install -y --no-install-recommends unzip \
  && rm -rf /var/lib/apt/lists/*

# The Amazon RDS certificate authorities, as one file for database clients to
# pass as their CA (mysqli's ssl_set(), or the MariaDB client's ssl-ca). PHP's
# MySQL driver only checks the server's certificate when it is given a CA, so
# the system trust store wouldn't help it, and the CAs are left out of that
# store so that other TLS (curl, composer, outbound APIs) doesn't trust them.
# Not pinned by hash: AWS adds CAs to the bundle and the weekly rebuild should
# pick them up. The checks below catch a wrong or broken download; they don't
# prove the file came from AWS.
RUN set -eux; \
    bundle=/usr/local/share/rds-global-bundle.pem; \
    curl -fsSLo "$bundle" https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem; \
    count=$(grep -c 'BEGIN CERTIFICATE' "$bundle"); \
    test "$count" -gt 10; \
    split=$(mktemp -d); \
    awk -v dir="$split" '/BEGIN CERTIFICATE/ { n++; f = sprintf("%s/%03d.pem", dir, n) } \
         f { print > f } \
         /END CERTIFICATE/ { close(f); f = "" }' "$bundle"; \
    test "$(ls "$split" | wc -l)" -eq "$count"; \
    for crt in "$split"/*.pem; do \
      openssl x509 -noout -subject -nameopt RFC2253 -in "$crt" \
        | grep -q 'OU=Amazon RDS,O=Amazon Web Services\\, Inc\.,' \
        || { echo "not an Amazon RDS CA: $crt" >&2; exit 1; }; \
    done; \
    rm -rf "$split"; \
    chmod 644 "$bundle"

# Serve WordPress from /var/www/wordpress rather than /var/www/html. The
# entrypoint copies WordPress into the working directory on first start.
ENV APACHE_DOCUMENT_ROOT=/var/www/wordpress
RUN mkdir -p /var/www/wordpress \
  && chown www-data:www-data /var/www/wordpress \
  && find /etc/apache2 -name '*.conf' -type f -exec sed -ri \
    -e 's!/var/www/html!/var/www/wordpress!g' \
    -e 's!Directory /var/www/!Directory /var/www/wordpress!g' '{}' +
WORKDIR /var/www/wordpress

# Production PHP settings, with the overrides in rootfs/ applied on top
RUN mv "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini"

COPY rootfs/ /

# rewrite is enabled upstream already; enabling it here keeps permalinks
# working if that changes. headers is needed by docker-harden.conf.
RUN a2enmod rewrite headers \
  && a2disconf security \
  && a2enconf docker-harden

# Describes this build, for apps to report (e.g. in a health check endpoint).
# Last, so a new build date doesn't invalidate the cache of earlier layers.
# Debian packages are listed with their package version (which changes for
# security fixes) and the upstream version.
ARG TARGETARCH
ARG BUILD_DATE
ARG BUILD_REVISION
ARG BUILD_URL
RUN set -eux; \
    mkdir -p /etc/wordpress-parent; \
    deb_version() { \
      dpkg-query -W -f='${db:Status-Abbrev} ${source:Package} ${Version}\n' \
        | awk -v src="$1" '$1 == "ii" && $2 == src { print $3; exit }'; \
    }; \
    APACHE_PACKAGE="$(deb_version apache2)"; \
    OPENSSL_PACKAGE="$(deb_version openssl)"; \
    COMPOSER_VERSION="$(COMPOSER_ALLOW_SUPERUSER=1 composer --version --no-ansi 2>/dev/null \
      | sed -n 's/^Composer version \([^ ]*\).*/\1/p')"; \
    for v in "$APACHE_PACKAGE" "$OPENSSL_PACKAGE" "$COMPOSER_VERSION"; do \
      [ -n "$v" ] || { echo "Missing component version" >&2; exit 1; }; \
    done; \
    export APACHE_PACKAGE OPENSSL_PACKAGE COMPOSER_VERSION; \
    BUILD_DATE="${BUILD_DATE:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}" php -r ' \
      $wp_version = (function () { \
        include "/usr/src/wordpress/wp-includes/version.php"; \
        return $wp_version; \
      })(); \
      $upstream = fn ($package) => preg_replace("/^\d+:|-[^-]*$/", "", $package); \
      echo json_encode([ \
        "image" => "cedyrn/wordpress-parent", \
        "wordpress_version" => $wp_version, \
        "php_version" => PHP_VERSION, \
        "debian_version" => trim(file_get_contents("/etc/debian_version")), \
        "components" => [ \
          "apache" => ["version" => $upstream(getenv("APACHE_PACKAGE")), "package" => getenv("APACHE_PACKAGE")], \
          "openssl" => ["version" => $upstream(getenv("OPENSSL_PACKAGE")), "package" => getenv("OPENSSL_PACKAGE")], \
          "composer" => ["version" => getenv("COMPOSER_VERSION")], \
        ], \
        "architecture" => getenv("TARGETARCH"), \
        "built_at" => getenv("BUILD_DATE"), \
        "source_revision" => getenv("BUILD_REVISION") ?: null, \
        "build_url" => getenv("BUILD_URL") ?: null, \
      ], JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES), "\n";' > /etc/wordpress-parent/build.json; \
    cat /etc/wordpress-parent/build.json
