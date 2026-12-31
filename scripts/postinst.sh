#!/bin/sh

if [ -f /opt/zimbra/onlyoffice/bin/jq ]; then
    chmod +x /opt/zimbra/onlyoffice/bin/jq
fi

if [ -f /opt/zimbra/onlyoffice/bin/zmonlyofficeconfig ]; then
    chmod +x /opt/zimbra/onlyoffice/bin/zmonlyofficeconfig
fi

if [ -f /opt/zimbra/onlyoffice/bin/process_id.json.bak ]; then
    mv -f /opt/zimbra/onlyoffice/bin/process_id.json.bak \
        /opt/zimbra/onlyoffice/bin/process_id.json
    /opt/zimbra/onlyoffice/bin/zmonlyofficeconfig
fi

if [ -d /opt/zimbra/onlyoffice ]; then
    chown -R root:root /opt/zimbra/onlyoffice/

    if [ -f /opt/zimbra/onlyoffice/bin/process_id.json ]; then
        chmod 775 /opt/zimbra/onlyoffice/bin/process_id.json
    fi

    mkdir -p /opt/zimbra/onlyoffice/documentserver/App_Data/cache
    chmod 755 /opt/zimbra/onlyoffice/documentserver/App_Data

    if getent passwd zimbra >/dev/null 2>&1 &&
       getent group zimbra >/dev/null 2>&1; then
        if [ -f /opt/zimbra/onlyoffice/bin/process_id.json ]; then
            chown zimbra:zimbra \
                /opt/zimbra/onlyoffice/bin/process_id.json
        fi

        chown -R zimbra:zimbra \
            /opt/zimbra/onlyoffice/documentserver/App_Data/cache/
    else
        echo "WARNING: zimbra user/group not found; skipping ownership changes."
    fi
fi
