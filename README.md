# Recovering an Order Book After Market Data Packet Loss

IE 421 Group 12 built an FPGA system that maintains a live order book from two redundant CME-style market data feeds. It removes duplicate packets and checks sequence numbers for gaps.

When a packet is missing, the system waits briefly for the backup feed. If the gap persists, it rebuilds the order book from an external snapshot, replays buffered updates, and resumes live processing.

[SystemVerilog implementation](final%20integration%20code/) · [Final report](final%20report/ie421_grp12_recovering_an_order_book_after_market_data_packet_loss.pdf)
