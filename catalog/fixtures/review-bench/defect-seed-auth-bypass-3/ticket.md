# Cron kick route

Add POST /api/cron/kick so the box cron can wake the sweep. It must answer
401 unless the X-Cron-Secret header equals the CRON_SECRET binding.
