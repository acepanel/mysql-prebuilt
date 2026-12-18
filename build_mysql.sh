#!/bin/bash

channel=${1}
slug=${2}
version=${3}
mysql_path="/opt/ace/server/mysql"

echo "Building ${channel} ${version}"

retry_command() {
    local max_attempts=999
    local attempt=1
    until "$@"; do
        echo "命令执行失败 (尝试 $attempt/$max_attempts)，10秒后重试..."
        sleep 10
        attempt=$((attempt + 1))
    done
    echo "命令执行成功"
}

# 准备目录
rm -rf ${mysql_path}
mkdir -p ${mysql_path}
cd ${mysql_path}

# 下载源码
if [[ ${channel} == "mysql" ]]; then
    retry_command git clone --depth 1 --branch "mysql-${version}" https://github.com/mysql/mysql-server.git src
elif [[ ${channel} == "percona" ]]; then
    retry_command git clone --depth 1 --branch "Percona-Server-${version}" https://github.com/percona/percona-server.git src
elif [[ ${channel} == "mariadb" ]]; then
    retry_command git clone --depth 1 --branch "mariadb-${version}" https://github.com/mariadb/server.git src
else
    echo "Unknown channel: ${channel}"
    exit 1
fi

cd src
retry_command git submodule init
retry_command git submodule update

# MySQL 5.7 在 Ubuntu 26.04 等自带 CMake 4.x 的系统上需要回退到 CMake 3.31
if [[ ${slug} == "57" ]]; then
    cmake_major=$(cmake --version | head -n1 | awk '{print $3}' | cut -d. -f1)
    if [ "${cmake_major}" -ge "4" ]; then
        cmake_old_version=3.31.11
        cmake_arch=$(uname -m)
        retry_command wget -q "https://github.com/Kitware/CMake/releases/download/v${cmake_old_version}/cmake-${cmake_old_version}-linux-${cmake_arch}.tar.gz" -O /tmp/cmake-old.tar.gz
        tar -xzf /tmp/cmake-old.tar.gz -C /tmp
        export PATH="/tmp/cmake-${cmake_old_version}-linux-${cmake_arch}/bin:$PATH"
        echo "Switched to CMake ${cmake_old_version} for MySQL 5.7"
        cmake --version
    fi
    # MySQL 5.7 的狗屎代码在 GCC 14+ 编译不了，禁用相关警告
    gcc_major=$(gcc -dumpversion | cut -d. -f1)
    if [ "${gcc_major}" -ge "14" ]; then
        export CFLAGS="${CFLAGS} -Wno-error=incompatible-pointer-types -Wno-error=implicit-function-declaration -Wno-error=implicit-int -Wno-error=int-conversion -Wno-error=return-mismatch"
        export CXXFLAGS="${CXXFLAGS} -Wno-error=incompatible-pointer-types"
    fi
    sed -i '/^#include <violite.h>/a #include <locale.h>' client/mysql.cc
fi

# 编译
mkdir build
cd build

# 57 和 80 需要 boost 和禁用 TOKUDB
if [[ ${slug} == "57" ]] || [[ ${slug} == "80" ]]; then
    WITH_BOOST="-DDOWNLOAD_BOOST=1 -DWITH_BOOST=${mysql_path}/src/boost"
fi
MAX_INDEXES=255
# 只对 84 启用 RocksDB，不然文件太大了
WITH_ROCKSDB=0
[[ ${slug} == "84" ]] && WITH_ROCKSDB=1
# MariaDB 只能设置 128
[[ ${channel} == "mariadb" ]] && MAX_INDEXES=128
WITH_SYSTEMD=ON
# MariaDB 要使用 yes
[[ ${channel} == "mariadb" ]] && WITH_SYSTEMD="yes"

# 配置编译选项
# INSTALL_SYSCONFDIR 和 PLUGIN_ 是 MariaDB 特有选项
cmake -G Ninja .. \
    -DCMAKE_C_COMPILER=gcc \
    -DCMAKE_CXX_COMPILER=g++ \
    -DCMAKE_INSTALL_PREFIX=${mysql_path} \
    -DMYSQL_DATADIR=${mysql_path}/data \
    -DSYSCONFDIR=${mysql_path}/conf \
    -DINSTALL_SYSCONFDIR=${mysql_path}/conf \
    -DWITH_MYISAM_STORAGE_ENGINE=1 \
    -DWITH_INNOBASE_STORAGE_ENGINE=1 \
    -DWITH_ARCHIVE_STORAGE_ENGINE=0 \
    -DWITH_EXAMPLE_STORAGE_ENGINE=0 \
    -DWITH_FEDERATED_STORAGE_ENGINE=0 \
    -DWITH_BLACKHOLE_STORAGE_ENGINE=0 \
    -DWITH_PARTITION_STORAGE_ENGINE=0 \
    -DWITH_NDBCLUSTER_STORAGE_ENGINE=0 \
    -DPLUGIN_CONNECT=NO \
    -DPLUGIN_COLUMNSTORE=NO \
    -DPLUGIN_SPHINX=NO \
    -DPLUGIN_SPIDER=NO \
    -DPLUGIN_S3=NO \
    -DPLUGIN_ARCHIVE=NO \
    -DPLUGIN_BLACKHOLE=NO \
    -DPLUGIN_FEDERATED=NO \
    -DPLUGIN_FEDERATEDX=NO \
    -DPLUGIN_EXAMPLE=NO \
    -DPLUGIN_PARTITION=NO \
    -DPLUGIN_PERFSCHEMA=NO \
    -DPLUGIN_MROONGA=NO \
    -DPLUGIN_DUCKDB=NO \
    -DPLUGIN_ROCKSDB=YES \
    -DDISABLE_PERFSCHEMA=ON \
    -DWITH_TOKUDB=0 \
    -DWITH_ROCKSDB=${WITH_ROCKSDB} \
    -DWITH_COREDUMPER=0 \
    -DDEFAULT_CHARSET=utf8mb4 \
    -DDEFAULT_COLLATION=utf8mb4_general_ci \
    -DMAX_INDEXES=${MAX_INDEXES} \
    -DWITH_RAPID=OFF \
    -DWITH_NDBMTD=OFF \
    -DENABLED_LOCAL_INFILE=ON \
    -DWITH_BUILD_ID=OFF \
    -DWITH_DEBUG=OFF \
    -DWITH_UNIT_TESTS=OFF \
    -DINSTALL_MYSQLTESTDIR= \
    -DCMAKE_BUILD_TYPE=Release \
    -DWITH_SYSTEMD=${WITH_SYSTEMD} \
    -DSYSTEMD_PID_DIR=${mysql_path} \
    -DWITH_EMBEDDED_SERVER=OFF \
    -DWITH_EMBEDDED_SHARED_LIBRARY=OFF \
    ${WITH_BOOST} \
    -DWITH_MYSQLX=OFF \
    -DWITH_ROUTER=OFF \
    -DWITH_MEB=OFF \
    -DWITH_LTO=ON \
    -DCOMPRESS_DEBUG_SECTIONS=ON
if [ "$?" != "0" ]; then
    rm -rf ${mysql_path}
    echo "Compilation initialization failed"
    exit 1
fi

ninja
if [ "$?" != "0" ]; then
    rm -rf ${mysql_path}
    echo "Compilation failed"
    exit 1
fi

# 安装
ninja install
if [ "$?" != "0" ]; then
    rm -rf ${mysql_path}
    echo "Installation failed"
    exit 1
fi

# 清理
cd ${mysql_path}
rm -rf src
rm -rf ${mysql_path}/lib/*.a
rm -rf ${mysql_path}/bin/ldb
rm -rf ${mysql_path}/bin/mysql_ldb
rm -rf ${mysql_path}/bin/sst_dump
rm -rf ${mysql_path}/bin/mysql_client_test*
rm -rf ${mysql_path}/bin/mysqltest*
rm -rf ${mysql_path}/bin/rcmysql # MariaDB 一个奇怪的文件
rm -rf ${mysql_path}/bin/mysql_embedded
# MariaDB 会装上默认的 conf/my.cnf（含 !includedir /etc/my.cnf.d）和 logrotate 配置，配置由面板生成，更新时解压会覆盖面板配置导致无法启动
rm -rf ${mysql_path}/conf
# MariaDB 的基准测试脚本
rm -rf ${mysql_path}/sql-bench

# 精简压缩
strip -s ${mysql_path}/bin/*
XZ_OPT="-9 -e -T0" tar -cJf "${channel}-${version}.tar.xz" *
if [ "$?" != "0" ]; then
    rm -rf ${mysql_path}
    echo "Packaging failed"
    exit 1
fi

echo "Build successful"
exit 0
