#!/bin/bash
# Repeats the checks one at a time so timings aren't disturbed, using what tools/*.sh built. A first start
# includes the database migrations. Three runs each, then the alpine test.
cd "$(dirname "$0")"
for i in 1 2 3; do
  ./check.sh kohakutou docker koh-cmp-kohakutou /opt/broker/broker /opt/client/client | tail -1
  ./check.sh truby docker koh-cmp-truby /opt/broker/broker /opt/client/client | tail -1
  ./check.sh ocran docker koh-cmp-ocran /opt/broker/broker /opt/client/client | tail -1
  ./check.sh tebako2 docker koh-cmp-tebako2 /opt/broker/broker /opt/client/client | tail -1
  ./check.sh tebako1 docker koh-cmp-tebako1 /opt/broker/broker /opt/client/client | tail -1
  ./check.sh cosmo docker koh-cmp-cosmo /opt/broker/broker "sh /opt/client/client" | tail -1
  ./check.sh kompo docker koh-cmp-kompo /opt/broker/broker /opt/client/client | tail -1
  DOCKER_ARGS="-e BROKER_BIND=0.0.0.0" ./check.sh rubytranspiler docker koh-cmp-rubytranspiler /opt/broker/broker /opt/client/client | tail -1
  ./check.sh cruby docker koh-cmp-cruby /opt/broker/broker /opt/client/client | tail -1
  ./check.sh cruby-standalone docker koh-cmp-cruby-standalone /opt/broker/broker /opt/client/client | tail -1
done
for t in kohakutou truby ocran tebako2 tebako1 rubytranspiler; do ./portable.sh "$t"; done
