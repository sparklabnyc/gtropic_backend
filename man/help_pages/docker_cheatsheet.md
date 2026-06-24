# Docker cheatsheet

## Useful commands for gtropic backend maintenance

```bash
# Build the gtropic production-ready pipeline image
# Optional: if private github repos needed, include
# --build-arg GITHUB_PAT=<your_token_here>
# If build seems stale, rebuild with --no-cache
docker build --target prod -t \
    gtropic:"$(git rev-parse --short HEAD)" .

# Run the gtropic production-ready pipeline
# --dns flags speed up curl data downloads
# --rm removes the container when it finishes running
# -v flags mount the secrets dir plus data and logs dirs
docker run --dns=1.1.1.1 --dns=8.8.8.8 --rm \
    -v "$HOME/.config/gtropic/secrets:/run/secrets:ro" \
    -v "$(pwd)/data:/project/data" \
    -v "$(pwd)/logs:/project/logs" \
    gtropic:"$(git rev-parse --short HEAD)"

# Build the gtropic development pipeline image
docker build --target dev -t gtropic:dev .

# Run the gtropic development pipeline:
docker run --dns=1.1.1.1 --dns=8.8.8.8 --rm \
    -v "$HOME/.config/gtropic/secrets:/run/secrets:ro" \
    -v "$(pwd)/src:/project/src" \
    -v "$(pwd)/run_gtropic_pipeline.sh:/project/run_gtropic_pipeline.sh" \
    -v "$(pwd)/data:/project/data" \
    -v "$(pwd)/logs:/project/logs" \
    gtropic:dev

# Start a container but override entrypoint to drop into shell instead.
# Useful for debugging the image interactively.
docker run --name debug -it \
    --dns=1.1.1.1 --dns=8.8.8.8 \
    -v "$HOME/.config/gtropic/secrets:/run/secrets:ro" \
    -v "$(pwd)/src:/project/src" \
    -v "$(pwd)/run_gtropic_pipeline.sh:/project/run_gtropic_pipeline.sh" \
    -v "$(pwd)/data:/project/data" \
    -v "$(pwd)/logs:/project/logs" \
    --entrypoint bash \
    gtropic:dev

# List all Docker containers (shows ID, image, status, name)
# -a displays all containers, even those that have stopped
# --filter only shows containers built from the gtropic Docker image
docker ps -a --filter ancestor=gtropic:latest

# Open a new shell in a running container (useful for debugging)
docker exec -it <container_id> bash

# See exit code, start/end time, and other metadata for any container
docker inspect <container_id>

# Show how much disk space containers, images, and volumes are using
docker system df

# Remove a stopped container
docker rm <container_id>

# Remove a named container
docker rm <container_name>

# Remove all stopped containers
docker container prune

# Remove everything unused — stopped containers, dangling images, unused networks
# Add --volumes to also remove unused volumes (be careful with this one)
docker system prune

# List all images with their size
docker images

# Remove an image
docker rmi <image_name>

# Remove all dangling images (untagged layers left over from failed builds)
docker image prune
```

## Images

```bash
# List all images with their size
docker images

# Remove an image
docker rmi <image_name>

# Remove all dangling images (untagged layers left over from failed builds)
docker image prune
```

## Containers

### Starting a container

```bash
# Start a container and attach to it (foreground)
docker run <image_name>

# Start a container in the background (detached)
docker run -d <image_name>

# Start a container with a custom name (easier to reference than the auto-generated name)
docker run --name my-run <image_name>

# Start a container but override the entrypoint to drop into a shell instead
# of running the pipeline — useful for debugging the image interactively
docker run -it --entrypoint bash <image_name>

# Start a stopped container that wasn't run with --rm
docker start <container_id>
```

### Attaching to a running container

```bash
# Open a new shell in a running container (most useful for debugging)
docker exec -it <container_id> bash

# Attach your terminal to a running container's stdout/stderr
docker attach <container_id>

# Follow the logs of a detached container in your current terminal
docker logs -f <container_id>

# Show only the last 50 lines of logs then follow
docker logs --tail 50 -f <container_id>
```

### Stopping a container

```bash
# Gracefully stop a running container (SIGTERM, then SIGKILL after 10s)
docker stop <container_id>

# Immediately kill a container (SIGKILL, no grace period)
docker kill <container_id>

# Stop a named container
docker stop my-run
```

### Finding container IDs

```bash
# List running containers (shows ID, image, status, name)
docker ps

# List all containers including stopped ones
docker ps -a

# Show only container IDs (useful for scripting)
docker ps -q

# Filter by image name
docker ps -a --filter ancestor=<image_name>
```

### Cleaning up

```bash
# Show how much disk space containers, images, and volumes are using
docker system df

# Remove a stopped container
docker rm <container_id>

# Remove a named container
docker rm my-run

# Remove all stopped containers
docker container prune

# Remove everything unused — stopped containers, dangling images, unused networks
# Add --volumes to also remove unused volumes (be careful with this one)
docker system prune
```

### Inspecting after a run

```bash
# See exit code, start/end time, and other metadata for any container
docker inspect <container_id>

# Shortcut to just get the exit code
docker inspect <container_id> --format='{{.State.ExitCode}}'

# Open a shell inside a running container (useful for debugging a stuck run)
docker exec -it <container_id> bash
```

### When to add the `--rm` flag

`--rm` automatically deletes the container (not the image) when it exits.

**Add `--rm` when:**
- Everything we care about is written to mounted volumes (e.g. `data/` and `logs/`) and the container itself holds nothing of value after it exits
- A pipeline is run repeatedly and we don't want a graveyard of stopped containers accumulating disk space

**Omit `--rm` when:**
- We want to run `docker inspect` or `docker logs` on the container after it exits to debug a failure
- The container writes output somewhere other than a mounted volume

While a pipeline is in development, we can omit `--rm` to inspect failed runs, then add it back once the pipeline is reliable.
