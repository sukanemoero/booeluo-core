# Build with make build on a dedicated rootless Podman builder.
# Supply reviewed image digests and rebuild on the dependency patch cadence.
ARG NODE_IMAGE
ARG RUBY_IMAGE
FROM ${NODE_IMAGE} AS node
FROM ${RUBY_IMAGE} AS base

RUN apt-get update && apt-get install -y --no-install-recommends imagemagick libpq5 \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
ENV RAILS_ENV=production NODE_ENV=production BUNDLE_DEPLOYMENT=1 \
    BUNDLE_PATH=/opt/bundle BUNDLE_WITHOUT=development:test HOME=/tmp NEW_RELIC_AGENT_ENABLED=false

FROM base AS build
RUN apt-get update && apt-get install -y --no-install-recommends build-essential git libpq-dev \
    && rm -rf /var/lib/apt/lists/*
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/npm
RUN ln -s /usr/local/lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm
COPY Gemfile Gemfile.lock ./
RUN bundle install
COPY package.json package-lock.json ./
RUN npm ci --include=dev
COPY . .
RUN DATABASE_URL=postgresql:///core_assets SECRET_KEY_BASE_DUMMY=1 bundle exec rails assets:precompile

FROM build AS historical-tests
ENV BUNDLE_WITHOUT=production
RUN bundle install
USER 1000:1000

FROM base AS runtime
COPY --from=build /opt/bundle /opt/bundle
COPY . .
COPY --from=build /app/public/assets /app/public/assets
ARG BOOELUO_BUILD_COMMIT=""
RUN printf '%s' "$BOOELUO_BUILD_COMMIT" > /app/config/build-commit
USER 1000:1000
ENTRYPOINT ["/app/script/core/runtime"]
CMD ["bundle", "exec", "puma", "-C", "config/puma.rb"]
