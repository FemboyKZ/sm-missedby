SPCOMP ?= spcomp64

fkz-missedby.smx: FORCE
	$(SPCOMP) fkz-missedby.sp -i include -o $@

FORCE:
