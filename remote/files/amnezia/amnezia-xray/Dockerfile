FROM alpine:3.22
ARG XRAY_RELEASE="v26.10.31"
RUN apk add --no-cache curl unzip bash openssl netcat-openbsd dumb-init
RUN apk --update upgrade --no-cache
RUN mkdir -p /opt/amnezia/xray
COPY start.sh /opt/amnezia/start.sh
RUN chmod a+x /opt/amnezia/start.sh
RUN curl -fsSL https://github.com/XTLS/Xray-core/releases/download/${XRAY_RELEASE}/Xray-linux-64.zip -o /root/xray.zip \
  && unzip -q /root/xray.zip -d /usr/bin/ && chmod a+x /usr/bin/xray && rm /root/xray.zip
ENTRYPOINT [ "dumb-init", "/opt/amnezia/start.sh" ]
