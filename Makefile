.PHONY: all clean

all: minimal_urlsession_repro LabRunner

minimal_urlsession_repro: minimal_urlsession_repro.swift
	swiftc minimal_urlsession_repro.swift -o minimal_urlsession_repro

LabRunner: LabRunner.mm
	clang++ -std=c++23 -fobjc-arc -framework Foundation LabRunner.mm -o LabRunner

clean:
	rm -f minimal_urlsession_repro LabRunner
