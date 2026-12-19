# Sourced by the entrypoint and by every gpadmin shell (including ssh commands).
source /usr/local/greenplum-db/greenplum_path.sh
export LANG=en_US.UTF-8
export USER=gpadmin LOGNAME=gpadmin   # required by gpconfig, not set in containers
export COORDINATOR_DATA_DIRECTORY=/data/coordinator/gpseg-1
export PGPORT=5432
export JAVA_HOME=/usr/lib/jvm/jre-11
export PXF_HOME=/usr/local/pxf-gp7
export PXF_BASE=/data/pxf
export PATH=$PXF_HOME/bin:$PATH
