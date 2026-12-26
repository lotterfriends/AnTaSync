FROM node:26-slim AS build
WORKDIR /src
COPY package.json package-lock.json ./
RUN npm ci
COPY build.mjs ./
COPY src ./src
COPY site ./site
RUN npm run build

FROM node:26-slim
COPY --from=build /src/dist/antasync-server.cjs /usr/local/bin/antasync-server
RUN mkdir /data && chown node:node /data
USER node
ENV ANTASYNC_DATA=/data ANTASYNC_HOST=0.0.0.0 ANTASYNC_PORT=8484
VOLUME /data
EXPOSE 8484
CMD ["antasync-server"]
