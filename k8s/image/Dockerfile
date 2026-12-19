# Runtime image: the released WarehousePG + PXF RPMs on Rocky Linux 9.
# Built by scripts/k8s-build-image.sh, which puts the RPMs into the context.
FROM rockylinux:9

ARG TIMEZONE=Asia/Seoul
ENV LANG=en_US.UTF-8

COPY rpms/ /tmp/rpms/
RUN dnf install -y epel-release \
    && dnf install -y /tmp/rpms/*.rpm \
         glibc-langpack-en java-11-openjdk-headless \
         diffutils findutils hostname iputils procps-ng util-linux \
    && dnf clean all \
    && rm -rf /tmp/rpms /var/cache/dnf \
    && ln -sfn "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime

# Fixed uid: it owns the data directories on the host.
RUN groupadd -g 7432 gpadmin \
    && useradd -u 7432 -g 7432 -m -s /bin/bash -p '*' gpadmin \
    && install -d -o gpadmin -g gpadmin -m 700 /home/gpadmin/.ssh /data \
    && ln -s /data/gpAdminLogs /home/gpadmin/gpAdminLogs \
    && chown -hR gpadmin:gpadmin /usr/local/greenplum-db-* /usr/local/pxf-gp7 /home/gpadmin

COPY whpg-env.sh /etc/whpg-env.sh
COPY ssh_config /etc/ssh/ssh_config.d/10-whpg.conf
COPY sshd_config /etc/ssh/whpg_sshd_config
COPY --chmod=0755 entrypoint.sh probe.sh /usr/local/bin/
RUN sed -i '1i source /etc/whpg-env.sh' /home/gpadmin/.bashrc

USER 7432:7432
WORKDIR /home/gpadmin

# Copy the PXF extension files into GPHOME, then fail the build on missing libraries.
RUN source /etc/whpg-env.sh \
    && pxf register \
    && postgres --gp-version \
    && ! ldd "$GPHOME/bin/postgres" | grep 'not found' \
    && python3 -c 'import psutil, psycopg2, yaml'

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
