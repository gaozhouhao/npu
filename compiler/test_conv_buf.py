"""Schedule cost, backwards compatibility and independent arithmetic checks."""
import unittest
import conv_buf
import target
import reference_int8
import reference_numpy
from graph_compiler import compile_graph
from check_graph_compiler import fixture


class ConvBufferTests(unittest.TestCase):
    def conv(self, h=56, w=56, c=64, n=64):
        return dict(opcode=2, flags=11, a=64, b=0x1000000, c=0x2000000,
                    param=0x3000000, m=h*w, n=n, k=9*c,
                    words10_12=[h+w*65536, c+0x3030000, 0x1010101])

    def test_splits(self):
        for d, mode, total in [(self.conv(), 3, 232*1024),
                               (self.conv(n=256), 4, 749568),
                               (self.conv(96,96), 3, 626688),
                               (self.conv(4,4,256,32), 2, 77824)]:
            choice = conv_buf.plan(d, {})
            self.assertEqual((choice['mode'],choice['total']), (mode,total))
            conv_buf.configure(d,choice)
            self.assertEqual(target.decode(target.encode(d)),d)
            self.assertEqual(len(target.encode(d)),64)
        self.assertTrue(choice['prefetch'])

    def test_full_input_single_weight_slot(self):
        # ResNet-50 7x7 Conv, 9 weight banks hold only one aligned 8-OC group.
        d = self.conv(7, 7, 512, 512)
        p = conv_buf.plan(d, {})
        self.assertEqual((p['mode'], p['nh'], p['ng'], p['prefetch']), (2, 1, 64, False))
        self.assertEqual((p['a_bytes'], p['b_bytes']), (25088, 2359296))
        self.assertEqual(p['a_ar'], conv_buf.burst_count(d['a'], d['a'] + 25088, 512))

    def test_burst_limits_and_signature(self):
        d = self.conv()
        cfg = conv_buf.plan(d, {})
        self.assertEqual((cfg['a_ar'], cfg['b_ar']), (402, 72))
        # Starting 64 bytes into a page adds a final short burst.
        d['b'] += 64
        cfg = conv_buf.plan(d, {})
        self.assertEqual((cfg['a_ar'], cfg['b_ar']), (402, 73))
        self.assertEqual(conv_buf.burst_count(4088, 4096+520, 512), 3)
        conv_buf.configure(d, cfg)
        d['conv_buf']['data_banks'] = 16
        with self.assertRaises(ValueError):
            target.encode(d)

    def test_fallback(self):
        for d in (self.conv(w=2048),self.conv(c=8192)):
            self.assertEqual(conv_buf.plan(d,{})['mode'],0)
        d = self.conv()
        d['flags'] |= 128
        self.assertEqual(conv_buf.plan(d,{})['mode'],0)
        d['flags'] = 0
        d['b'] += 4
        self.assertEqual(conv_buf.plan(d,{})['mode'],0)

    def test_p4_handoffs_do_not_cross_subcommands(self):
        d = self.conv(n=256)
        cfg = dict(conv_buf_policy='balanced', flexcross_p4=True)
        schedule = conv_buf.plan(d, cfg)
        # 56 pixels per row, 4x4 array, K=576. No ragged spatial tiles.
        pairs = 56*56//4 * (256//4) * 3 - schedule['nh']*schedule['ng']
        self.assertEqual(schedule['tile_handoffs'], pairs)
        self.assertNotIn('tile_handoffs', conv_buf.plan(d, {}))
        conv_buf.configure(d, schedule)
        self.assertEqual(target.decode(target.encode(d)), d)

    def test_p4_ddr_only_still_ranks_residency(self):
        d = self.conv(1, 17, 4096, 4)
        d.update(k=4096, words10_12=[1+17*65536, 4096+0x1010000, 0x101])
        self.assertEqual(conv_buf.plan(d, {}), {'mode': 0})
        choice = conv_buf.plan(d, dict(flexcross_p4=True), preference='b')
        self.assertEqual((choice['mode'], choice['dataflow_flags']), (0, 64))
        self.assertEqual(choice['tile_handoffs'], 5*16-1)
        conv_buf.configure(d, choice)
        target.validate_descriptor(d, target.hardware_defaults())

    def test_forced_residency_on_direct_and_traffic_paths(self):
        # The benchmark's fallback case has no legal CBUF window. A
        # previously compiled A flag must not override CONV_DATAFLOW=b.
        direct = self.conv(1, 17, 4096, 4)
        direct.update(k=4096, words10_12=[1+17*65536, 4096+0x1010000, 0x101])
        for d, cfg, expected_mode, a_flag in (
                (direct, {}, 0, 0),
                (self.conv(), dict(conv_buf_policy='traffic'), 3, 32)):
            d['flags'] |= 32
            for preference, flag in (('b', 64), ('a', a_flag)):
                selected = conv_buf.plan(d, cfg, preference)
                self.assertEqual((selected['mode'], selected['dataflow_flags']),
                                 (expected_mode, flag))
                conv_buf.configure(d, selected)
                self.assertEqual(d['flags'], 11 | flag)
                target.validate_descriptor(d, target.hardware_defaults())

    def test_joint_single_k_selection(self):
        # Whole layer M < N, but the buffered command has M=196 and N=16.
        d = self.conv(14, 14, 256, 1024)
        d.update(k=256, words10_12=[14*65537, 256+0x1010000, 0x101])
        new = conv_buf.plan(d, {})
        old = conv_buf.plan(d, {'conv_buf_policy': 'traffic'})
        self.assertEqual((new['oc_tile'], new['dataflow_flags']), (16, 64))
        self.assertEqual(new['estimated_read_bytes'], old['total'])
        forced = conv_buf.plan(d, {}, preference='a')
        self.assertEqual(forced['dataflow_flags'], 0)
        self.assertLess(new['estimated_cycles'], forced['estimated_cycles'])
        conv_buf.configure(d, new)
        self.assertEqual(d['flags'], 11 | 64)
        target.validate_descriptor(d, target.hardware_defaults())
        self.assertEqual(target.decode(target.encode(d)), d)

    def test_direct_competes_with_legal_buffer_plan(self):
        d = self.conv(7, 7, 512, 512)
        d['flags'] |= 32
        low = conv_buf.plan(d, {'conv_buf_policy': 'balanced'})
        conv_buf.configure(d, low)
        self.assertEqual(low['mode'], 2)
        direct = conv_buf.plan(d, {}, preference='auto')
        self.assertEqual((direct['mode'], direct['dataflow_flags']), (0, 32))
        self.assertLess(direct['estimated_cycles'], low['estimated_cycles'])
        self.assertGreater(direct['estimated_read_bytes'], low['estimated_read_bytes'])
        conv_buf.configure(d, direct)
        self.assertNotIn('conv_buf', d)
        self.assertEqual(target.decode(target.encode(d)), d)
        target.validate_descriptor(d, target.hardware_defaults())

    def test_grouped_b_joint_choice_and_forced_modes(self):
        d = self.conv(28, 28, 128, 128)
        d['flags'] |= 32
        auto = conv_buf.plan(d, {})
        forced_a = conv_buf.plan(d, {}, preference='a')
        self.assertEqual((auto['oc_tile'], auto['dataflow_flags']), (4, 64))
        self.assertEqual(forced_a['dataflow_flags'], 32)
        self.assertLess(100*auto['grouped_b_cycles'], 96*auto['grouped_a_cycles'])
        self.assertLess(auto['estimated_cycles'], forced_a['estimated_cycles'])
        self.assertEqual(auto['estimated_read_bytes'], forced_a['estimated_read_bytes'])
        conv_buf.configure(d, auto)
        self.assertEqual(d['flags'], 11 | 64)
        target.validate_descriptor(d, target.hardware_defaults())
        self.assertEqual(target.decode(target.encode(d)), d)
        wide = self.conv(7, 7, 512, 512)
        self.assertEqual(conv_buf.plan(wide, {}, 'b')['dataflow_flags'], 64)
        # Fused pooling retains raster order even when B is requested.
        fused = self.conv(4, 4, 32, 8)
        fused['flags'] |= 128 | 32
        self.assertEqual(conv_buf.plan(fused, {}, 'b')['dataflow_flags'], 32)

    def test_grouped_b_counts_each_partial_group_and_short_k(self):
        # M=17 takes two B groups. K=288 is a full slice plus a short one.
        d = self.conv(1, 17, 32, 8)
        patch = conv_buf._patch(d, {})
        estimate = conv_buf._estimate(d, {}, dict(mode=0), 64, patch)
        a_bytes = patch[1]*2
        self.assertEqual(estimate['estimated_read_bytes'], a_bytes + 2*8*288)
        smaller = conv_buf._estimate(d, dict(a_reuse_block_size=2),
                                     dict(mode=0), 64, patch)
        self.assertEqual(smaller['estimated_read_bytes'], a_bytes + 3*8*288)

    def test_balance_and_spatial_padding(self):
        d = self.conv(28, 28, 512, 1024)
        d.update(m=14*14, k=512, flags=11 | 32,
                 words10_12=[28*65537, 512+0x1010000, 0x202])
        old = conv_buf.plan(d, {'conv_buf_policy': 'traffic'})
        low = conv_buf.plan(d, {'conv_buf_policy': 'balanced'})
        new = conv_buf.plan(d, {})
        self.assertEqual(old['total'], low['estimated_read_bytes'])
        self.assertEqual((low['output_tile_h'], new['output_tile_h']), (1, 2))
        self.assertLess(new['estimated_cycles'], low['estimated_cycles'])
        self.assertGreater(new['estimated_read_bytes'], low['estimated_read_bytes'])
        # A strict cycle objective can prefer even more traffic.
        fastest = conv_buf.plan(d, {'conv_buf_cycle_slack_pct': 0})
        self.assertLessEqual(fastest['estimated_cycles'], new['estimated_cycles'])
        self.assertGreaterEqual(fastest['estimated_read_bytes'], new['estimated_read_bytes'])

    def test_padding_can_overlap_single_n_tile_weight_reads(self):
        # Every 256-byte channel vector is either an entire K tile or a
        # padding lane. Charging both DMA and zero generation in full
        # wrongly favors splitting the image and reloading the weights.
        d = self.conv(14, 14, 256, 256)
        d['flags'] |= 32
        plan = conv_buf.plan(d, {})
        self.assertEqual((plan['mode'], plan['nh'], plan['oc_tile']), (2, 1, 4))
        self.assertEqual(plan['estimated_read_bytes'], 14*14*256 + 9*256*256)

    def test_balanced_breaks_volume_ties_by_cycles(self):
        d = self.conv(14, 14, 1024, 256)
        d.update(k=1024, flags=11 | 32,
                 words10_12=[14*65537, 1024+0x1010000, 0x101])
        old = conv_buf.plan(d, {'conv_buf_policy': 'traffic'})
        low = conv_buf.plan(d, {'conv_buf_policy': 'balanced'})
        self.assertEqual(old['total'], low['total'])
        self.assertEqual((old['oc_tile'], low['oc_tile']), (8, 4))
        conv_buf.configure(d, low)
        target.validate_descriptor(d, target.hardware_defaults())

    def test_cost_configuration_and_padding(self):
        for cfg in ({'conv_buf_policy': 'unknown'}, {'conv_buf_cycle_slack_pct': -1},
                    {'conv_ddr_read_latency': -1}):
            with self.assertRaises(ValueError):
                conv_buf.plan(self.conv(), cfg)
        for size, outputs, kernel, step, pad in [(7, 7, 3, 1, 1), (14, 7, 3, 2, 1),
                                                 (7, 4, 3, 2, 1), (8, 3, 4, 2, 0)]:
            expected = sum(0 <= y*step+k-pad < size for y in range(outputs)
                           for k in range(kernel))
            self.assertEqual(conv_buf._valid_taps(size, outputs, kernel, step, pad), expected)

    def test_graph(self):
        graph, cfg, profile, inputs = fixture()
        base, old, cmds = compile_graph(graph,cfg,profile,inputs)
        self.assertNotIn('conv_schedule', base)
        for policy in ('cycles', 'balanced', 'traffic'):
            config = dict(cfg, conv_buf_enable=True, conv_buf_policy=policy)
            plan, new, enabled = compile_graph(graph, config, profile, inputs)
            self.assertNotEqual(cmds, enabled)
            self.assertEqual(len(cmds), len(enabled))
            self.assertEqual(plan['conv_schedule']['policy'], policy)
            decisions = plan['conv_schedule']['layers']
            for i, d in enumerate(plan['commands']):
                if d['opcode'] != 2:
                    self.assertNotIn(str(i), decisions)
                    self.assertEqual(base['commands'][i], d)
                    continue
                self.assertEqual('conv_buf' in d, bool(decisions[str(i)]['mode']))
                if policy == 'traffic':
                    self.assertIn('conv_buf', d)
                    self.assertEqual(base['commands'][i]['flags'], d['flags'])
            for ref in [reference_int8, reference_numpy]:
                self.assertEqual(ref.execute(old,cmds)[1], ref.execute(new,enabled)[1])
