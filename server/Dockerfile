FROM node:26-slim
WORKDIR /app
COPY package.json ./
COPY src ./src
RUN mkdir /data && chown node:node /data
USER node
ENV ANTASYNC_DATA=/data ANTASYNC_HOST=0.0.0.0 ANTASYNC_PORT=8484
VOLUME /data
EXPOSE 8484
CMD ["node", "src/main.ts"]
