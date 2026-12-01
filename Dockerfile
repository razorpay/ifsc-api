FROM --platform=linux/amd64 c.rzp.io/razorpay/rzp-docker-image-inventory-multi-arch:rzp-golden-image-base-ruby-3.3-alpine3.24 AS rdbbuilder

# Set the working directory
WORKDIR /app

# Configure Bundler to install gems locally and add the gem bin path
# to the container's main PATH environment variable.
ENV BUNDLE_PATH="vendor/bundle" \
    BUNDLE_BIN="vendor/bundle/bin" \
    BUNDLE_GEMFILE="Gemfile.build"
ENV PATH="/app/vendor/bundle/bin:$PATH"

# Layer 1: Install OS dependencies and the correct Bundler version.
RUN apk --no-cache add redis && \
    gem install bundler -v 2.4.10

# Copy dependency files only (cached unless Gemfile.build changes)
COPY Gemfile.build* /app/

# Layer 2: Install the application's gems.
RUN bundle install --jobs=$(nproc) --retry 3

## Don't change the above lines since these lines are cached with cache image

# Copy build script and data files (cache-busting boundary)
COPY init.rb /app/
COPY data /app/data/

# Layer 3: Run the database seeding script.
RUN echo "** Builder: Starting redis-server in the background... **" && \
    redis-server & REDIS_PID=$! && \
    echo "** Builder: Waiting for Redis to be ready... **" && \
    while ! redis-cli ping > /dev/null 2>&1; do sleep 1; done && \
    echo "** Builder: Redis is ready. Running build script... **" && \
    ruby init.rb && \
    echo "** Builder: Build script finished. Shutting down Redis... **" && \
    redis-cli shutdown && \
    wait $REDIS_PID && \
    echo "** Builder: Redis shut down. Stage complete. **"


# ---- Final Stage ----
# This stage builds the final, lean runtime image for the application.
# It will be built for all target platforms (amd64, arm64).
FROM c.rzp.io/razorpay/rzp-docker-image-inventory-multi-arch:rzp-golden-image-base-ruby-3.3-alpine3.24

WORKDIR /app

# Apply the same robust PATH configuration to the final image.
ENV BUNDLE_PATH="vendor/bundle" \
    BUNDLE_BIN="vendor/bundle/bin" \
    BUNDLE_GEMFILE="Gemfile"
ENV PATH="/app/vendor/bundle/bin:$PATH"

# Install only the necessary runtime dependencies.
RUN echo "** Final: Installing OS dependencies... **" && \
    apk --no-cache add dumb-init redis libstdc++ curl

COPY Gemfile Gemfile.lock /app/

# Install production gems.
RUN echo "** Final: Installing gems... **" && \
    apk --no-cache add --virtual .build-deps g++ make && \
    gem install bundler -v 2.4.10 && \
    bundle config set --local without 'testing' && \
    bundle install --jobs=$(nproc) --retry 3 && \
    apk del .build-deps && \
    echo "** Final: Gem installation complete. **"

# Create a non-root user for security best practices.
RUN addgroup -S appgroup && adduser -S appuser -G appgroup && \
    mkdir -p /data && \
    chown -R appuser:appgroup /data

USER appuser

# Copy the pre-built Redis database from the amd64-only builder stage.
# This works for all target platforms.
COPY --from=rdbbuilder --chown=appuser:appgroup /app/dump.rdb /data/
COPY --chown=appuser:appgroup . .

EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
  CMD curl -f http://localhost:3000 || exit 1

ENTRYPOINT ["/app/entrypoint.sh"]
