# Onishi keyboard layout baseline for Windows 11 Scancode Map.
#
# Mirrors platforms/macos/keyboard/onishi.json (25-key base layout) plus the
# F1 <-> CapsLock swap expected by rebuildup/key-map-kanata win/kanata-jis.kbd
# so the base layout works before logon, at UAC prompts, and as the foundation
# for Windows Kanata layers without requiring ChgKey.
#
# Scancode values are PC/AT Set 1 make codes (16-bit little-endian words in
# HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layout\Scancode Map):
#   From = physical key scancode (QWERTY position)
#   To   = logical key scancode emitted to Windows
@{
    Name = 'onishi-base'
    Description = 'Onishi 25-key base layout plus F1/CapsLock swap (Windows Scancode Map)'
    Mappings = @(
        # Top row
        @{ From = 0x0011; To = 0x0026; Note = 'W -> L' }
        @{ From = 0x0012; To = 0x0016; Note = 'E -> U' }
        @{ From = 0x0013; To = 0x0033; Note = 'R -> Comma' }
        @{ From = 0x0014; To = 0x0034; Note = 'T -> Period' }
        @{ From = 0x0015; To = 0x0021; Note = 'Y -> F' }
        @{ From = 0x0016; To = 0x0011; Note = 'U -> W' }
        @{ From = 0x0017; To = 0x0013; Note = 'I -> R' }
        @{ From = 0x0018; To = 0x0015; Note = 'O -> Y' }
        # Home row
        @{ From = 0x001E; To = 0x0012; Note = 'A -> E' }
        @{ From = 0x001F; To = 0x0017; Note = 'S -> I' }
        @{ From = 0x0020; To = 0x001E; Note = 'D -> A' }
        @{ From = 0x0021; To = 0x0018; Note = 'F -> O' }
        @{ From = 0x0022; To = 0x000C; Note = 'G -> Hyphen' }
        @{ From = 0x0023; To = 0x0025; Note = 'H -> K' }
        @{ From = 0x0024; To = 0x0014; Note = 'J -> T' }
        @{ From = 0x0025; To = 0x0031; Note = 'K -> N' }
        @{ From = 0x0026; To = 0x001F; Note = 'L -> S' }
        @{ From = 0x0027; To = 0x0023; Note = 'Semicolon -> H' }
        # Bottom row and hyphen
        @{ From = 0x0030; To = 0x0027; Note = 'B -> Semicolon' }
        @{ From = 0x0031; To = 0x0022; Note = 'N -> G' }
        @{ From = 0x0032; To = 0x0020; Note = 'M -> D' }
        @{ From = 0x0033; To = 0x0032; Note = 'Comma -> M' }
        @{ From = 0x0034; To = 0x0024; Note = 'Period -> J' }
        @{ From = 0x0035; To = 0x0030; Note = 'Slash -> B' }
        @{ From = 0x000C; To = 0x0035; Note = 'Hyphen -> Slash' }
        # Kanata base/extra layer foundation (F1 <-> CapsLock)
        @{ From = 0x003B; To = 0x003A; Note = 'F1 -> CapsLock' }
        @{ From = 0x003A; To = 0x003B; Note = 'CapsLock -> F1' }
    )
}
