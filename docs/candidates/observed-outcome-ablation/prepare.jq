# Each routing-plan file was exported and validated against its native DB independently.
def fix($domain; $plan; $ids):
  {domain:$domain,source:$plan[0].source,questions:$questions[0][$domain],
   cards:[$plan[0].cards[] | select(any(.ids[]; . as $id | $ids | index($id)))]};
[
 fix("linux"; $primary; ["NVMe-v5.10","Renesas-v5.10","SATA-v5.10"]),
 fix("packages"; $secondary; ["libcurl-static","liblzma-static","libpcre2-8-static"]),
 fix("binary"; $binary; ["mime-type","neighbor-mime-type"])
][]
