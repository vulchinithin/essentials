#!/usr/bin/env bash
set -e
trap 'echo "ERROR on line $LINENO (last: $LAST_CMD)"; echo "See $DEBUG_LOG"; exit 1' ERR

### --- Logging Setup ---
DEBUG_LOG="/tmp/bigdata_quick_debug.log"
: > "$DEBUG_LOG"
function run_step() {
  echo -e "\n--- STEP: $1 ---" | tee -a "$DEBUG_LOG"
  shift; LAST_CMD="$*"
  echo "\$ $LAST_CMD" >> "$DEBUG_LOG"
  eval "$@" >> "$DEBUG_LOG" 2>&1
}

echo "Quick Debug Log - $(date)"       >> "$DEBUG_LOG"
echo "OS: $(lsb_release -d | cut -f2)" >> "$DEBUG_LOG"
echo "Kernel: $(uname -r)"             >> "$DEBUG_LOG"

run_step "Java version"        java -version
run_step "Python version"      python3 --version || true

### --- 1) OS DEPENDENCIES & JAVA ---
run_step "apt-get update"      sudo apt-get update
run_step "Install base deps"   sudo apt-get install -y \
    openjdk-17-jdk git openssh-server rsync iproute2 wget tar net-tools \
    software-properties-common \
    python3.12 python3.12-venv python3.12-dev python3-pip python3-full

### --- 2) PYTHON VENV for PySpark ---
VENV="$HOME/pyspark_venv"
if [ ! -d "$VENV" ]; then
  run_step "Create venv"        python3.12 -m venv "$VENV"
fi
source "$VENV/bin/activate"
run_step "Upgrade pip & wheel" pip install --upgrade pip wheel
run_step "Install pyspark+pandas" pip install pyspark pandas

### --- 3) ENV VARS ---
export JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64
export PYSPARK_PYTHON="$VENV/bin/python"
export HADOOP_HOME=/opt/hadoop
export HIVE_HOME=/opt/hive
export SPARK_HOME=/opt/spark
export PATH=$PATH:$JAVA_HOME/bin:$HADOOP_HOME/bin:$HADOOP_HOME/sbin:$HIVE_HOME/bin:$SPARK_HOME/bin

grep -qxF '# BigData Stack Start' ~/.bashrc || cat >>~/.bashrc <<EOF

# BigData Stack Start
export JAVA_HOME=$JAVA_HOME
export PYSPARK_PYTHON=$PYSPARK_PYTHON
export HADOOP_HOME=$HADOOP_HOME
export HIVE_HOME=$HIVE_HOME
export SPARK_HOME=$SPARK_HOME
export PATH=\$PATH:\$JAVA_HOME/bin:\$HADOOP_HOME/bin:\$HADOOP_HOME/sbin:\$HIVE_HOME/bin:\$SPARK_HOME/bin
# BigData Stack End
EOF

### --- 4) HADOOP 3.4.4 ---
HADOOP_VER=3.4.4
if [ ! -d "$HADOOP_HOME" ]; then
  run_step "Download Hadoop"      wget -q "https://downloads.apache.org/hadoop/common/hadoop-${HADOOP_VER}/hadoop-${HADOOP_VER}.tar.gz" -P /tmp
  run_step "Extract Hadoop"       sudo tar -xzf "/tmp/hadoop-${HADOOP_VER}.tar.gz" -C /opt
  run_step "Move Hadoop"          sudo mv "/opt/hadoop-${HADOOP_VER}" "$HADOOP_HOME"
  run_step "Chown Hadoop dir"     sudo chown -R $USER:$USER "$HADOOP_HOME"
fi

# Make sure the temp and HDFS storage dirs exist
run_step "Make hadoop_tmp"       sudo mkdir -p /opt/hadoop_tmp && sudo chown $USER:$USER /opt/hadoop_tmp
run_step "Make HDFS dirs"        mkdir -p "$HADOOP_HOME/hdfs/namenode" "$HADOOP_HOME/hdfs/datanode"
run_step "Set perms on HDFS dirs" sudo chown -R $USER:$USER "$HADOOP_HOME/hdfs"

# Minimal core-site & hdfs-site
cat >"$HADOOP_HOME/etc/hadoop/core-site.xml" <<EOF
<configuration>
  <property><name>fs.defaultFS</name><value>hdfs://localhost:9000</value></property>
  <property><name>hadoop.tmp.dir</name><value>/opt/hadoop_tmp</value></property>
</configuration>
EOF
cat >"$HADOOP_HOME/etc/hadoop/hdfs-site.xml" <<EOF
<configuration>
  <property><name>dfs.replication</name><value>1</value></property>
  <property><name>dfs.namenode.name.dir</name><value>file://${HADOOP_HOME}/hdfs/namenode</value></property>
  <property><name>dfs.datanode.data.dir</name><value>file://${HADOOP_HOME}/hdfs/datanode</value></property>
</configuration>
EOF

run_step "Format NameNode"        hdfs namenode -format -force

### --- 5) CLEANUP STALE HDFS PROCS/ID FILES ---
run_step "Kill any Hadoop daemons" \
  pkill -f NameNode || true && pkill -f DataNode || true && pkill -f SecondaryNameNode || true
run_step "Remove HDFS pid files"   rm -f /tmp/hadoop-${USER}-*.pid /tmp/hadoop-start-*.log

### --- 6) START HDFS & YARN ---
run_step "Start HDFS (NameNode+Datanode+SNN)" start-dfs.sh
# Configure YARN
cat >"$HADOOP_HOME/etc/hadoop/mapred-site.xml" <<EOF
<configuration>
  <property><name>mapreduce.framework.name</name><value>yarn</value></property>
</configuration>
EOF
cat >"$HADOOP_HOME/etc/hadoop/yarn-site.xml" <<EOF
<configuration>
  <property><name>yarn.nodemanager.aux-services</name><value>mapreduce_shuffle</value></property>
</configuration>
EOF
run_step "Start YARN (ResMgr+NMgr)" start-yarn.sh

### --- 7) HIVE 3.1.3 ---
HIVE_VER=3.1.3
if [ ! -d "$HIVE_HOME" ]; then
  run_step "Download Hive"        wget -q "https://archive.apache.org/dist/hive/hive-${HIVE_VER}/apache-hive-${HIVE_VER}-bin.tar.gz" -P /tmp
  run_step "Extract Hive"         sudo tar -xzf "/tmp/apache-hive-${HIVE_VER}-bin.tar.gz" -C /opt
  run_step "Move Hive"            sudo mv "/opt/apache-hive-${HIVE_VER}-bin" "$HIVE_HOME"
  run_step "Chown Hive dir"       sudo chown -R $USER:$USER "$HIVE_HOME"
fi

rm -rf "$HIVE_HOME/metastore_db"/*.lck
export HIVE_CONF_DIR="$HIVE_HOME/conf"
run_step "Init Hive schema"       schematool -dbType derby -initSchema --verbose

nohup "$HIVE_HOME/bin/hiveserver2" > /tmp/hiveserver2.log 2>&1 &
timeout=120
while ! ss -tuln | grep -q ":10000" && ((timeout--)); do sleep 1; done
if (( timeout == 0 )); then
  echo "HiveServer2 timed out" >&2; exit 1
fi

### --- 8) SPARK 3.4.1 ---
SPARK_VER=3.4.1
if [ ! -d "$SPARK_HOME" ]; then
  run_step "Download Spark"       wget -q "https://archive.apache.org/dist/spark/spark-${SPARK_VER}/spark-${SPARK_VER}-bin-hadoop3.tgz" -P /tmp
  run_step "Extract Spark"        sudo tar -xzf "/tmp/spark-${SPARK_VER}-bin-hadoop3.tgz" -C /opt
  run_step "Move Spark"           sudo mv "/opt/spark-${SPARK_VER}-bin-hadoop3" "$SPARK_HOME"
  run_step "Chown Spark dir"      sudo chown -R $USER:$USER "$SPARK_HOME"
fi

run_step "Integrate Hive conf"     cp "$HIVE_HOME/conf/hive-site.xml" "$SPARK_HOME/conf/"
run_step "Start Spark master"      start-master.sh
run_step "Start Spark worker"      start-worker.sh spark://localhost:7077

echo -e "\n=== INSTALL COMPLETE ==="
echo "Activate your PySpark venv with:   source $VENV/bin/activate"
echo "Hadoop UI:    http://localhost:9870"
echo "YARN UI:      http://localhost:8088"
echo "Spark Master: http://localhost:8080"
echo "Full log:     $DEBUG_LOG"

