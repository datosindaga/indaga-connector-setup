## Indaga Deploy

#### Proxying the app for HTTPS

1. Create neccesary variables:
```sh
export PARTICIPANT=<YOUR EDC PARTICIPANT>
export SUBDOMAIN=<YOUR SUBDOMAIN>
export DOMAIN=<YOUR DOMAIN>
```
2a. With nginx, use the /opt/.indaga-deploy/indaga-dataspace-connector/nginx/proxy.conf.template:
```sh
envsubst '$DOMAIN $SUBDOMAIN $PARTICIPANT' < /opt/.indaga-deploy/indaga-dataspace-connector/nginx/proxy.conf.template > <YOUR_NGINX_CONF_FOLDER>/${SUBDOMAIN}.${DOMAIN}.conf
```
2b. With Apache2, use the /opt/.indaga-deploy/indaga-dataspace-connector/httpd/connector.indaga.io.conf:
```sh
export APACHE="apache2"
envsubst '$DOMAIN $SUBDOMAIN $PARTICIPANT $APACHE' < /opt/.indaga-deploy/indaga-dataspace-connector/httpd/connector.indaga.io.conf > <YOUR_APACHE2_CONF_FOLDER>/${SUBDOMAIN}.${DOMAIN}.conf
```
2c. With HTTPD, use the /opt/.indaga-deploy/indaga-dataspace-connector/httpd/connector.indaga.io.conf:
```sh
export APACHE="httpd"
envsubst '$DOMAIN $SUBDOMAIN $PARTICIPANT $APACHE' < /opt/.indaga-deploy/indaga-dataspace-connector/httpd/connector.indaga.io.conf > <YOUR_APACHE2_CONF_FOLDER>/${SUBDOMAIN}.${DOMAIN}.conf
```
3a. Check SSL files with NGINX (<NGINX_FOLDER>/ssl):
>    - `${DOMAIN}.fullchain.crt`: Fullchain Domain certificate
>    - `${DOMAIN}.key`: Domain key
>    - `ca-bundle-${DOMAIN}.crt`: CA certificate

3b. Check SSL files with Apache (<APACHE_FOLDER>/ssl.crt):
>    - `${DOMAIN}.crt`: Domain certificate
>    - `${DOMAIN}.key`: Domain key
>    - `ca-bundle-${DOMAIN}.crt`: CA certificate

4. Restart your proxy.


#### Install

1. Prepare environment and deploy databases:
```sh
[ ! -d /opt/.indaga ] && mkdir /opt/.indaga
cd /opt/.indaga
cp /opt/.indaga-deploy/indaga-dataspace-connector/indaga-dataspace-connector-init.sh indaga-dataspace-connector-init.sh
#PARTICIPANT is the same as used in the edc-connector setup
echo $PARTICIPANT
echo $DOMAIN
echo $SUBDOMAIN
SERVICE_DNS=https://$SUBDOMAIN.$DOMAIN
chmod +x indaga-dataspace-connector-init.sh && ./indaga-dataspace-connector-init.sh $SERVICE_DNS
rm -rf indaga-dataspace-connector-init.sh
```
2. Check all properties file are correctly configured.
3. Launch compose connector up:
```sh
docker compose -f /opt/.indaga/indaga-dataspace-connector-core.yml up -d
```
4. Wait to auth connector is healthy and modify flyapp TOKEN in connector service:
```sh
watch -n 2 docker ps -a
TOKEN=\`docker logs indaga-core-auth-1 | grep "TOKEN to Fly Apps generated" | awk -F': ' '{print \$NF}'\`
echo \$TOKEN
sed -i "s#\\\${FLYTHINGS_AUTH_TOKEN}#\${TOKEN}#" /opt/indaga-dataspace-connector/application.properties
docker restart indaga-core-connector-1 
```
5. Save and remove the /opt/.indaga/.pass

##### Options
- indaga-dataspace-connector-init.sh options:
  - --no-databases
  - --no-apps
  - --proxy
  - --nginx (depends on --proxy to take effect)
  - --jwt-sign-key ES256 (Default RS256; options: RS256, ES256)

---

#### Linking Indaga Dataspace Connector with the EDC

After the installation, and after creating the first user. You need to Link Indaga Dataspace Connector with the EDC.

1. Access with your user to the Indaga Dataspace Connector.
2. Click on the "person" icon on the top of the sidebar and select "Connector Properties". ![](screenshots/sidebar.png)
3. Fill the properties with the ones explained in the [EDC README](../edc-connector/README.md#configuration-values-for-the-dataspace-connector-app) ![](screenshots/properties.png)
4. Click "Save".
---

#### Version update

##### Upgrade to 1.3.0

Existing participants (connector 1.0.x, 1.1.x or 1.2.x) are upgraded with `upgrade-1.3.0/upgrade.sh`, one machine at a time.
It backs up the databases, configuration and images, runs the OAuth SQL migrations in order (skipping the ones already
applied), recreates OAuth (`alpha`), the connector (`latest`) and the EDC (`latest`, with federated catalog and Prometheus),
and checks that the DID has not changed. It stops at the first error, before redeploying anything else.

From 1.3.0 the connector database is migrated by Liquibase when the connector starts: there are no connector SQL scripts to
run by hand, also when coming from 1.0.x. Old rows that break a new constraint do not block the start: the constraint is left
`NOT VALID` or as it was, and `upgrade.sh connector` / `verify` list them.

The connector 1.3.0 and OAuth `alpha` read the object storage settings from `s3.storage.*` instead of `s3.minio.*`:
`upgrade.sh oauth` and `upgrade.sh connector` rename the keys in `application.properties` (the bucket does not change).

HTTP Pull transfers now expire 7 days after the token was issued (EDC `fly.edc.dataplane.http.pull.ttl`, default `P7D`): open
HTTP Pull transfers older than that are completed within a minute of the EDC upgrade. There is no limit on downloads per
transfer by default.

Requirements: root, `docker compose`, `curl`, `openssl`, `jq`, `docker login registry.itg.es`, 2 GB free under `/opt/.backups`.

1. Download the new version of this repository:
```sh
cd /tmp && curl -L https://github.com/datosindaga/indaga-connector-setup/archive/refs/heads/main.zip -o deploy.zip
unzip -q deploy.zip && rm -rf /opt/.indaga-deploy && mv indaga-connector-setup-main /opt/.indaga-deploy && rm deploy.zip
```
2. Pre-flight checks (read-only):
```sh
sudo bash /opt/.indaga-deploy/indaga-dataspace-connector/upgrade-1.3.0/upgrade.sh check
```
3. Upgrade. It prints `BACKUP OK`, `OAUTH OK`, `CONNECTOR OK`, `EDC OK` and `VERIFY OK`:
```sh
sudo bash /opt/.indaga-deploy/indaga-dataspace-connector/upgrade-1.3.0/upgrade.sh all
```
4. Check the result at any time with `upgrade.sh verify`: images, Liquibase changesets, DID, federated catalog and Prometheus targets.

If a step fails, fix the cause and run `all` again: completed migrations are not applied twice and the first backup stays
as the rollback point. To go back to the previous versions (databases, configuration and images):
```sh
sudo bash /opt/.indaga-deploy/indaga-dataspace-connector/upgrade-1.3.0/upgrade.sh rollback
```
The upgraded database is kept as `indaga_upgraded_<date>`. Run `upgrade.sh` without arguments to see every step; paths can be
overridden with environment variables.

A machine with several EDC participants under `/opt/indaga-edc/` is upgraded in one run: every participant is backed up
(`edc/<participant>/` in the backup), upgraded, checked and rolled back. Auth, the connector and their database are shared by
all of them, so there is one rollback point per machine. `EDC_DIR=/opt/indaga-edc/<participant>` limits the EDC steps to one
participant; a participant upgraded later is added to the same rollback point.

##### Docker Compose

```sh
cd /opt/.indaga
docker compose -f /opt/.indaga/indaga-dataspace-connector-core.yml pull
docker compose -f /opt/.indaga/indaga-dataspace-connector-core.yml up -d --force-recreate
```

##### Docker Swarm

```sh
docker stack deploy --resolve-image "always" --compose-file=/opt/.indaga/indaga-dataspace-connector-core.swarm.yml indaga-dataspace-connector --with-registry-auth
```

#### Uninstall

```sh
cd /opt/.indaga
docker compose -f indaga-dataspace-connector-core.yml down
docker compose -f indaga-dataspace-connector-databases.yml down
docker volume rm $(docker volume ls -q)
rm -rf /opt/.indaga 
rm -rf /opt/indaga-auth /opt/indaga-dataspace-connector
```

---

#### Port Services

##### DBs

| Service    |   Ports    |
| :--------- | :--------: |
| PostgreSQL |    5432    |
| MinIO      | 9090, 9091 |

##### Core Compose

| Service             | Ports |
| :------------------ | :---: |
| Auth                | 8080  |
| Indaga Connector    | 8980  |
| EDC Connector Nginx | 9080  |