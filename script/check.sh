#!/bin/sh
# 静态检查与单元测试的一站式入口：格式、编译、交叉引用、类型分析、单测。
# 数据库集成测试请另跑 HEX_OFFLINE=1 ./script/test-pg.sh。
set -eu
cd "$(dirname "$0")/.."

echo '== erlfmt =='
rebar3 fmt --check
echo '== compile =='
rebar3 compile
echo '== xref =='
rebar3 xref
echo '== dialyzer =='
rebar3 dialyzer
echo '== eunit =='
rebar3 eunit

echo 'all checks passed'
