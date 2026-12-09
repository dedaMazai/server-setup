#!/bin/bash
echo "Container startup"
if [ -f /opt/amnezia/xray/server.json ]; then exec xray -config /opt/amnezia/xray/server.json; fi
tail -f /dev/null
