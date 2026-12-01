# Resolve original-output recommendations through cached file rows

The synapse plan can recommend a file range or an interval in an original observation. Both have owner-local scalar bindings. For an owner with cached file rows, the original implementation counted original-output intervals in the value calculation but only prepared independent shared-file offers for focus, citations, file-addressed synapses and bundles. The output-fragment path also requires a context envelope, which the shared file template lacks. Such an interval could affect an existing overlapping offer while lacking an independent offer of its own.

The candidate feeds both kinds of synaptic coordinates to the same owner-bound row lookup. The lookup keeps the existing provenance, record closure, duplicate elimination and wire budget checks. The answer protocol and the source evidence used to score the experiment are independent of this change.
