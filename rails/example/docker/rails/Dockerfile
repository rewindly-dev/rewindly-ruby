FROM ruby:3.3-slim

RUN apt-get update
RUN DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -y \
  build-essential \
  default-libmysqlclient-dev \
  git

WORKDIR /app
