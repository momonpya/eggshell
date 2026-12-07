import Eggshell.Retrieval.Synapses.SynapseUsage

open Eggshell.Synapses.Extraction

-- Repeated and decreasing numbers, empty lines, tabs, gaps and multibyte source.
#guard ContinuedRows.encode "2\t\tvalue\n3\t\n4\tEND SOURCE\n4\tsame\n1\t先\n8\tx\n9\t\t後\n" ==
    "2\t\tvalue\n\t\n\tEND SOURCE\n4\tsame\n1\t先\n8\tx\n\t\t後\n"

#guard ContinuedRows.decode none "\tstray" == none
#guard ContinuedRows.decode (some 8) "\t\t後" == some (9,"\t後")
#guard ContinuedRows.decode (some 8) "100\tx" == some (100,"x")
