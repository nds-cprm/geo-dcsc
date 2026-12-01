# Base: geonode-base do NDS/CPRM, multiarquitetura (amd64 e arm64), com o Python do Ubuntu, o virtualenv
# em /usr/src/venv e o postgresql-client do PGDG (pg_dump/psql do backup do GeoNode). A tag escolhe as
# duas versões: ubuntu-<24.04|26.04>-pg<versão>, publicadas do PostgreSQL 15 em diante para os dois
# Ubuntus. Cada uma tem a variante -devel (compiladores e pacotes -dev, para depuração) e tags datadas
# (ex.: ubuntu-24.04-pg17-20261201), fixas, para builds reproduzíveis; a sem data acompanha a mais nova.
# Este padrão é o usado pelo GitHub Actions. O docker-compose.yml passa a mesma base com a versão do
# postgresql-client tirada do POSTGRES_BASE_IMAGE_VERSION do .env (cliente e banco do stack na mesma
# versão): ao trocar o Ubuntu aqui, troque lá também. Para testar outra base sem mudar os arquivos:
#   ./geosdc build --build-arg GEONODE_BASE_IMAGE=<imagem> django
#   - o pg_dump precisa ser da mesma versão do servidor (PostgreSQL 17) ou mais nova;
#   - a 26.04 (Python 3.14) não instala o GeoNode 5.0.3 (lxml==5.2.1 e pylibmc==1.6.3 fixados sem wheel
#     para 3.14);
#   - ao trocar a versão do Ubuntu, acompanhe o python-version do .github/workflows/lint.yml.
ARG GEONODE_BASE_IMAGE=docker.io/ndscprm/geonode-base:ubuntu-24.04-pg17
FROM ${GEONODE_BASE_IMAGE}

# https://specs.opencontainers.org/image-spec/annotations/
# Todas as chaves são declaradas aqui para não herdar os valores da imagem base (que descrevem a base,
# não o projeto). VERSION, REVISION e CREATED vêm do build (o workflow docker-image.yml os preenche), por
# exemplo:
#   --build-arg VERSION=$(git describe --tags --always) --build-arg REVISION=$(git rev-parse HEAD) \
#   --build-arg CREATED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
ARG GEONODE_BASE_IMAGE
ARG VERSION=dev
ARG REVISION=unknown
ARG CREATED=unknown
LABEL org.opencontainers.image.title="GeoSDC" \
      org.opencontainers.image.description="Instância GeoNode da Defesa Civil de Santa Catarina" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.created="${CREATED}" \
      org.opencontainers.image.authors="NDS CPRM" \
      org.opencontainers.image.vendor="Defesa Civil de Santa Catarina" \
      org.opencontainers.image.url="https://github.com/nds-cprm/geo-dcsc" \
      org.opencontainers.image.source="https://github.com/nds-cprm/geo-dcsc" \
      org.opencontainers.image.documentation="https://github.com/nds-cprm/geo-dcsc#readme" \
      org.opencontainers.image.licenses="GPL-3.0-or-later" \
      org.opencontainers.image.base.name="${GEONODE_BASE_IMAGE}"

RUN mkdir -p /usr/src/project

# A base já traz curl, wget, unzip e gnupg2, e o venv com pip/setuptools/wheel atualizados e o invoke.
# Ela não define locale; o C.UTF-8 já vem na glibc do Ubuntu 24.04, sem "locales"/"locale-gen".
ENV LC_ALL=C.UTF-8 \
    LANG=C.UTF-8

WORKDIR /usr/src/project

# Só o requirements.txt antes do pip install: o restante do src/ (tasks.py, entrypoint.sh...) vem no
# COPY src/ abaixo, sem invalidar o cache das dependências a cada mudança nos scripts.
COPY src/requirements.txt /usr/src/project/

# --no-cache-dir: a base não define PIP_NO_CACHE_DIR, e o cache dos downloads ficaria na camada.
# --exists-action w responde "wipe" se o pip perguntar o que fazer com um diretório que já existe (antes
# era "yes w |", um pipe que o hadolint recusa sem pipefail, e com pipefail o SIGPIPE do yes falharia)
RUN pip install --no-cache-dir --exists-action w --src /usr/src -r requirements.txt

# Correções de segurança: versões mais novas que as fixadas pelo GeoNode (ex.: Pillow), em
# requirements-overrides.txt (onde o Dependabot as acompanha). --no-deps porque o resolvedor do pip
# recusaria a combinação; o build-smoke-test.sh aceita só essas divergências no pip check.
COPY src/requirements-overrides.txt /usr/src/project/
RUN pip install --no-cache-dir --no-deps -r requirements-overrides.txt

# --chmod no COPY: permissão definida na própria camada, sem um RUN chmod que duplicaria os arquivos.
COPY --chmod=755 src/wait-for-databases.sh /usr/bin/wait-for-databases
COPY --chmod=755 src/celery.sh /usr/bin/celery-commands
COPY --chmod=755 src/celery-cmd /usr/bin/celery-cmd
# Sem root (qualquer UID do grupo 0, como o UID aleatório do OpenShift): o COPY preserva as permissões
# do host, que podem não dar leitura a "outros" (ex.: entrypoint.sh 700). --chmod=755 deixa código e
# scripts legíveis/executáveis por qualquer UID, sem escrita. O modo numérico vale igual para arquivos
# e diretórios, então todo arquivo ganha o bit de execução (inofensivo: o diretório é somente leitura
# em runtime); o modo simbólico (a+rX,go-w) não é aceito pelo Podman/Buildah. Evita um RUN chmod -R,
# que duplicaria todo o src/ numa camada nova.
COPY --chmod=755 src/ /usr/src/project/

# Bytecode do projeto pré-compilado, porque em runtime o /usr/src/project é somente leitura.
# O smoke test da base confere o venv depois dos pacotes do projeto (GDAL, psycopg2, pylibmc, uWSGI,
# pip check...); o build-smoke-test.sh o roda aceitando só as divergências do pip check que vêm de
# requirements-overrides.txt. Qualquer outra falha derruba o build.
RUN python -m compileall -q /usr/src/project/geosdc && \
    ./build-smoke-test.sh

# HOME no /tmp, exclusivo de cada container (tmpfs no compose): .override_env do entrypoint, fixtures
# geradas e estado do celery beat. O que é compartilhado entre containers fica em /tmp/geonode (volume).
# /var/log (logs do uWSGI, Celery e invoke) gravável por qualquer UID do grupo 0; tmpfs no compose.
ENV HOME=/tmp
RUN chgrp 0 /var/log && chmod g=u /var/log

# Pontos de montagem dos volumes compartilhados com grupo 0 e g=u: num volume novo, o primeiro
# container que o monta define, pelo copy-up, dono e permissões a partir deste diretório. O django
# sobe antes do geoserver e também monta o data dir do GeoServer, então precisa prepará-lo.
# /tmp/geonode: TMPDIR (temporários do Python), em disco e não no tmpfs do /tmp.
RUN mkdir -p /mnt/volumes/statics /geoserver_data/data /backup_restore /data /tmp/geonode &&\
    chgrp -R 0 /mnt/volumes/statics /geoserver_data/data /backup_restore /data /tmp/geonode &&\
    chmod -R g=u /mnt/volumes/statics /geoserver_data/data /backup_restore /data /tmp/geonode

# Temporários do Python (tempfile: uploads do Django, arquivos que o GeoNode gera e copia para os
# assets/mídia) em /tmp/geonode, volume em disco compartilhado entre django e celery: não ocupam
# memória e, copiados para os volumes, não levam o rótulo SELinux privado do tmpfs deste container.
ENV TMPDIR=/tmp/geonode

# Atalho para o manage.py dentro do container (django/celery): geosdc-cli <comando>
# Instalado no bin do virtualenv (/usr/src/venv/bin, primeiro no PATH da imagem base).
# Fica após o pip install para não invalidar o cache das dependências.
COPY --chmod=755 src/geosdc-cli /usr/src/venv/bin/geosdc-cli
# RUN yes w | pip install -e .

EXPOSE 8000
