# Traffic report confirmations

Tower should append an integer `reporter_count` to each existing row of
`public.traffic_reports`. Compute it before masking, counting distinct non-null
authenticated reporter IDs for the same kind within 60 metres of the row
in the active two-hour window, including the row's author. Exclude withdrawn
and expired reports. Keep the existing masked user_id, row IDs, insert path
and read grants. Expose no additional identities.

iOS retries the old column list when the column is absent or forbidden.
After a refusal it uses the old column list until the next launch.
Missing or null counts leave other drivers' reports visible without influencing
alternates. Own reports still count. Congestion and speed traps never steer.
