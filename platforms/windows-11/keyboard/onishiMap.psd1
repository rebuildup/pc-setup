# Onishi base layout (25-key permutation) as PC/AT Set 1 hardware scancodes.
#
# Mirrors platforms/macos/keyboard/onishi.json 1:1 so the OS/kernel layer
# provides the same base layout on Windows (including the sign-in screen and
# without requiring kanata or ChgKey).
#
# From / To are 16-bit PC/AT Set 1 scancodes (extended keys use 0xE0xx).
# Windows writes each entry in `Scancode Map` as little-endian:
#   [ToLow, ToHigh, FromLow, FromHigh]
@{
    Name        = 'onishi'
    Description = 'Onishi 25-key base layout (matches platforms/macos/keyboard/onishi.json)'
    Mappings    = @(
        @{ From = 0x000C; To = 0x0035; FromKey = '-'; ToKey = '/' }
        @{ From = 0x0011; To = 0x0026; FromKey = 'W'; ToKey = 'L' }
        @{ From = 0x0012; To = 0x0016; FromKey = 'E'; ToKey = 'U' }
        @{ From = 0x0013; To = 0x0033; FromKey = 'R'; ToKey = ',' }
        @{ From = 0x0014; To = 0x0034; FromKey = 'T'; ToKey = '.' }
        @{ From = 0x0015; To = 0x0021; FromKey = 'Y'; ToKey = 'F' }
        @{ From = 0x0016; To = 0x0011; FromKey = 'U'; ToKey = 'W' }
        @{ From = 0x0017; To = 0x0013; FromKey = 'I'; ToKey = 'R' }
        @{ From = 0x0018; To = 0x0015; FromKey = 'O'; ToKey = 'Y' }
        @{ From = 0x001E; To = 0x0012; FromKey = 'A'; ToKey = 'E' }
        @{ From = 0x001F; To = 0x0017; FromKey = 'S'; ToKey = 'I' }
        @{ From = 0x0020; To = 0x001E; FromKey = 'D'; ToKey = 'A' }
        @{ From = 0x0021; To = 0x0018; FromKey = 'F'; ToKey = 'O' }
        @{ From = 0x0022; To = 0x000C; FromKey = 'G'; ToKey = '-' }
        @{ From = 0x0023; To = 0x0025; FromKey = 'H'; ToKey = 'K' }
        @{ From = 0x0024; To = 0x0014; FromKey = 'J'; ToKey = 'T' }
        @{ From = 0x0025; To = 0x0031; FromKey = 'K'; ToKey = 'N' }
        @{ From = 0x0026; To = 0x001F; FromKey = 'L'; ToKey = 'S' }
        @{ From = 0x0027; To = 0x0023; FromKey = ';'; ToKey = 'H' }
        @{ From = 0x0030; To = 0x0027; FromKey = 'B'; ToKey = ';' }
        @{ From = 0x0031; To = 0x0022; FromKey = 'N'; ToKey = 'G' }
        @{ From = 0x0032; To = 0x0020; FromKey = 'M'; ToKey = 'D' }
        @{ From = 0x0033; To = 0x0032; FromKey = ','; ToKey = 'M' }
        @{ From = 0x0034; To = 0x0024; FromKey = '.'; ToKey = 'J' }
        @{ From = 0x0035; To = 0x0030; FromKey = '/'; ToKey = 'B' }
    )
}
