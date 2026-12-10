'use strict';

// Limit "Running time [hours]" to the wall-time cap of the chosen QOS.
// Values are the QOS MaxWall from `sacctmgr show qos` on Hazel; requesting
// more than this makes sbatch reject the job (QOSMaxWallDurationPerJobLimit).
const QOS_MAX_HOURS = {
  short: 2,
  normal: 96,
  // p_brc (240 h) removed: it only runs on n#### nodes, which OnDemand can't proxy.
};

const queueField = $('#batch_connect_session_context_igv_queue');
const hoursField = $('#batch_connect_session_context_bc_num_hours');

function enforceHoursLimit() {
  const qos = (queueField.val() || '').split(':')[1];
  const maxHours = QOS_MAX_HOURS[qos];
  if (!maxHours) return;

  hoursField.attr('max', maxHours);
  const hours = parseInt(hoursField.val(), 10);
  if (hours > maxHours) hoursField.val(maxHours);
}

$(document).ready(function () {
  enforceHoursLimit();
  queueField.on('change', enforceHoursLimit);
  hoursField.on('change', enforceHoursLimit);
});
