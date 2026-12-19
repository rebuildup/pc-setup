@echo off
echo USER=%USERNAME% >> C:\Users\rebui\src\pc-setup\.tmp-520\s4u-proof.txt
whoami >> C:\Users\rebui\src\pc-setup\.tmp-520\s4u-proof.txt
dir C:\Users\rebui\src\pc-setup\.tmp-520\fixture-child.ps1 >> C:\Users\rebui\src\pc-setup\.tmp-520\s4u-proof.txt 2>&1
echo SESSION=%SESSIONNAME% >> C:\Users\rebui\src\pc-setup\.tmp-520\s4u-proof.txt
